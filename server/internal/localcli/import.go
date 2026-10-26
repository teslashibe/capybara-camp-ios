package localcli

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"unicode"

	_ "modernc.org/sqlite"
)

const maxRecord = 32 << 20

var errStop = errors.New("stop reading")

func titleFor(raw string) string {
	var out []rune
	space := false
	for _, r := range raw {
		if unicode.IsSpace(r) || r >= 0x1c && r <= 0x1f {
			space = len(out) > 0
			continue
		}
		if space {
			out = append(out, ' ')
			space = false
			if len(out) == 110 {
				break
			}
		}
		out = append(out, r)
		if len(out) == 110 {
			break
		}
	}
	title := string(out)
	if strings.HasPrefix(title, "<") || strings.HasPrefix(title, "# AGENTS.md") || strings.HasPrefix(title, "You are ") {
		return "Imported session"
	}
	if title == "" {
		return "Untitled session"
	}
	return title
}

func textBlocks(value any) string {
	if s, ok := value.(string); ok {
		return s
	}
	var text []string
	for _, item := range array(value) {
		d := object(item)
		if str(d["type"]) == "text" || str(d["type"]) == "input_text" || str(d["type"]) == "output_text" {
			if s, ok := d["text"].(string); ok {
				text = append(text, s)
			}
		}
	}
	return strings.Join(text, "\n")
}
func str(v any) string {
	switch v := v.(type) {
	case string:
		return v
	case []byte:
		return string(v)
	}
	return ""
}
func number(v any) float64 {
	switch v := v.(type) {
	case float64:
		return v
	case int64:
		return float64(v)
	case int:
		return float64(v)
	case json.Number:
		n, _ := v.Float64()
		return n
	}
	return 0
}
func object(v any) map[string]any { d, _ := v.(map[string]any); return d }
func array(v any) []any           { a, _ := v.([]any); return a }
func boolean(v any) bool {
	if b, ok := v.(bool); ok {
		return b
	}
	return number(v) != 0
}

func readLines(ctx context.Context, path string, strict bool, visit func(int, map[string]any) error) error {
	return readLinesN(ctx, path, strict, 0, visit)
}

func readLinesN(ctx context.Context, path string, strict bool, limit int, visit func(int, map[string]any) error) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	return scanLines(ctx, f, strict, limit, visit)
}

func scanLines(ctx context.Context, input io.Reader, strict bool, limit int, visit func(int, map[string]any) error) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 65536), maxRecord)
	line := 0
	for (limit <= 0 || line < limit) && scanner.Scan() {
		if err := ctx.Err(); err != nil {
			return err
		}
		var d map[string]any
		err := json.Unmarshal(scanner.Bytes(), &d)
		if err != nil || d == nil {
			if strict && strings.TrimSpace(scanner.Text()) != "" {
				return errors.New("The transcript is incomplete; sharing will retry after it is written")
			}
		} else if err := visit(line, d); err != nil {
			if errors.Is(err, errStop) {
				return nil
			}
			return err
		}
		line++
	}
	if err := scanner.Err(); err != nil {
		return fmt.Errorf("Read session record (limit 32 MiB): %w", err)
	}
	return ctx.Err()
}

func openReadDB(path string) (*sql.DB, error) {
	u := url.URL{Scheme: "file", Path: path}
	q := u.Query()
	q.Set("mode", "ro")
	q.Add("_pragma", "query_only(1)")
	q.Add("_pragma", "busy_timeout(3000)")
	u.RawQuery = q.Encode()
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	return db, nil
}

// queryer is a database or one pinned connection of it.
type queryer interface {
	QueryContext(context.Context, string, ...any) (*sql.Rows, error)
}

func tableColumns(ctx context.Context, db queryer, table string) (map[string]bool, error) {
	if table != "threads" {
		return nil, errors.New("Unsupported local table")
	}
	rows, err := db.QueryContext(ctx, "PRAGMA table_info(threads)")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	cols := map[string]bool{}
	for rows.Next() {
		var cid, name, typ, notnull, defaultValue, pk any
		if err := rows.Scan(&cid, &name, &typ, &notnull, &defaultValue, &pk); err != nil {
			return nil, err
		}
		cols[str(name)] = true
	}
	return cols, rows.Err()
}

func detectProvider(root string) string {
	if !isDir(root) {
		return ""
	}
	if isFile(filepath.Join(root, "state_5.sqlite")) {
		return "Codex"
	}
	if isDir(filepath.Join(root, "projects")) {
		return "Claude"
	}
	if isDir(filepath.Join(root, "sessions")) || isDir(filepath.Join(root, "archived_sessions")) {
		return "Codex"
	}
	return ""
}

func makeSession(source Source, id, title, cwd, path string, updated float64) Session {
	return Session{ID: source.ID + ":" + id, SessionID: id, Provider: source.Provider, SourceID: source.ID, SourceLabel: source.Label,
		Root: source.Root, Title: titleFor(title), CWD: cwd, Path: path, Updated: updated, Backend: source.Backend}
}

// homes are the folders whose .codex* and .claude* entries are profiles.
func (a *App) homes() []string {
	homes := []string{a.Config.Home}
	if entries, err := os.ReadDir(a.Config.UsersDir); err == nil {
		for _, entry := range entries {
			path := filepath.Join(a.Config.UsersDir, entry.Name())
			if path != a.Config.Home && !strings.HasPrefix(entry.Name(), ".") && isDir(path) {
				homes = append(homes, path)
			}
		}
	}
	return homes
}

func (a *App) sources() ([]Source, []string, error) {
	var saved []string
	if err := readJSON(filepath.Join(a.Config.Support, "sources.json"), &saved); err != nil && !os.IsNotExist(err) {
		return nil, nil, err
	}
	var roots []string
	for _, home := range a.homes() {
		if entries, err := os.ReadDir(home); err == nil {
			for _, e := range entries {
				if strings.HasPrefix(e.Name(), ".codex") || strings.HasPrefix(e.Name(), ".claude") {
					path := filepath.Join(home, e.Name())
					if isDir(path) {
						roots = append(roots, path)
					}
				}
			}
		}
	}
	roots = append(roots, saved...)
	roots = append(roots, a.Config.ProfileRoots...)
	result := []Source{}
	seen := map[string]bool{}
	for _, raw := range roots {
		root, err := canonical(raw, a.Config.Home)
		if err != nil || seen[root] || !a.withinFixture(root) {
			continue
		}
		provider := detectProvider(root)
		if provider == "" {
			continue
		}
		seen[root] = true
		label := filepath.Base(root)
		if filepath.Dir(root) != a.Config.Home {
			label = filepath.Base(filepath.Dir(root)) + "/" + label
		}
		source := Source{ID: provider + ":" + root, Provider: provider, Root: root, Label: label}
		// A Camp-managed provider profile shows its own name; the provider
		// stays Codex. A damaged record keeps the folder name.
		if record, err := readProviderRecord(root); provider == "Codex" && err == nil && record != nil {
			source.Label, source.Backend = record.Name, record.backend()
		}
		result = append(result, source)
	}
	return result, saved, nil
}

// codexQuery is the threads select list shared by Scan and the session feed.
// SQLite cuts the title: a card shows at most 110 runes, and a Codex title
// can hold a whole pasted prompt.
type codexQuery struct {
	names    []string
	exprs    []string
	stamp    string
	archived bool
}

func newCodexQuery(cols map[string]bool) (codexQuery, error) {
	q := codexQuery{names: []string{"id", "title", "cwd", "updated_at", "rollout_path", "source"}, stamp: "updated_at"}
	for _, name := range q.names {
		if !cols[name] {
			return codexQuery{}, errors.New("This Codex database has an unsupported threads schema")
		}
	}
	for _, name := range []string{"creator_account_id", "archived", "model", "reasoning_effort", "updated_at_ms"} {
		if cols[name] {
			q.names = append(q.names, name)
		}
	}
	if cols["updated_at_ms"] {
		q.stamp = "updated_at_ms"
	}
	q.archived = cols["archived"]
	q.exprs = append([]string{}, q.names...)
	q.exprs[1] = "substr(title,1,1024)"
	return q, nil
}

func (q codexQuery) scan(rows *sql.Rows) (map[string]any, error) {
	values := make([]any, len(q.names))
	refs := make([]any, len(q.names))
	for i := range refs {
		refs[i] = &values[i]
	}
	if err := rows.Scan(refs...); err != nil {
		return nil, err
	}
	d := map[string]any{}
	for i, key := range q.names {
		d[key] = values[i]
	}
	return d, nil
}

// codexRowSession turns one threads row into a card. Subagent threads stay
// under their parent and are not cards.
func codexRowSession(source Source, d map[string]any) (Session, bool) {
	var origin map[string]any
	_ = json.Unmarshal([]byte(str(d["source"])), &origin)
	if _, child := origin["subagent"]; child {
		return Session{}, false
	}
	s := makeSession(source, str(d["id"]), str(d["title"]), str(d["cwd"]), str(d["rollout_path"]), number(d["updated_at"]))
	s.AccountID = str(d["creator_account_id"])
	s.Archived = boolean(d["archived"])
	// The columns follow settings changed since the last turn, so they are
	// what an idle thread runs next. The tier is only in the rollout.
	s.Model = str(d["model"])
	s.Effort = observedEffort(d["reasoning_effort"])
	return s, true
}

// codexRolloutSession reads the first record of a legacy rollout. ok is false
// for a file that has no session id.
func codexRolloutSession(ctx context.Context, source Source, folder, path string) (s Session, ok bool, err error) {
	err = readLinesN(ctx, path, false, 1, func(_ int, v map[string]any) error {
		p := object(v["payload"])
		id := str(p["id"])
		if id == "" {
			id = str(p["session_id"])
		}
		if id == "" {
			return errStop
		}
		stat, err := os.Stat(path)
		if err != nil {
			return err
		}
		title := str(p["title"])
		if title == "" {
			title = "Codex session"
		}
		s = makeSession(source, id, title, str(p["cwd"]), path, float64(stat.ModTime().UnixNano())/1e9)
		s.Archived = folder == "archived_sessions"
		ok = true
		return errStop
	})
	return s, ok, err
}

var codexRolloutFolders = []string{"sessions", "archived_sessions"}

// codexRolloutOrder sorts legacy rollouts the way Scan walks them.
func codexRolloutOrder(root, path string) (string, string, bool) {
	for i, folder := range codexRolloutFolders {
		if rel, ok := within(filepath.Join(root, folder), path); ok {
			return folder, fmt.Sprint(i) + "\x00" + strings.ReplaceAll(rel, string(filepath.Separator), "\x00"), true
		}
	}
	return "", "", false
}

func codexRolloutFiles(ctx context.Context, source Source) (*fileSessions, error) {
	files := newFileSessions()
	for _, folder := range codexRolloutFolders {
		base := filepath.Join(source.Root, folder)
		if !isDir(base) {
			continue
		}
		err := filepath.WalkDir(base, func(path string, d os.DirEntry, walkErr error) error {
			if walkErr != nil {
				return walkErr
			}
			if d.IsDir() || !strings.HasSuffix(path, ".jsonl") {
				return nil
			}
			s, ok, err := codexRolloutSession(ctx, source, folder, path)
			if err != nil || !ok {
				return err
			}
			_, order, _ := codexRolloutOrder(source.Root, path)
			files.put(path, order, s)
			return nil
		})
		if err != nil {
			return nil, err
		}
	}
	return files, nil
}

// Older threads keep model and effort from the threads columns with no tier;
// Codex compresses their rollouts to .jsonl.zst, which Camp does not read.
const codexTierRows = 1000

func codexSessions(ctx context.Context, source Source, tiers tierCache) ([]Session, error) {
	feed := &feedSource{source: source}
	defer feed.close()
	if err := feed.read(ctx, &scanCache{claude: map[string]cacheEntry{}, tiers: tiers}, nil); err != nil {
		return nil, err
	}
	return feed.sessions(nil), nil
}

// Bump importCacheVersion whenever a scan reads more from a transcript, so
// sessions cached by an older reader are read again.
const importCacheVersion = 2

// importCache is import-cache.json.
type importCache struct {
	Version int                   `json:"version"`
	Claude  map[string]cacheEntry `json:"claude"`
	Codex   map[string]tierEntry  `json:"codex"`
}

// Codex and Claude Code only append to a transcript, so a file that grew in
// place is read on from the last whole line an earlier read saw (Read). A
// replaced, shorter or rewritten file is read again in full.
type cacheEntry struct {
	Signature []int64 `json:"signature"`
	Session   Session `json:"session"`
	// The transcript was searched for ultracode markers. Sessions with Claude
	// Desktop settings skip that search.
	Markers bool `json:"markers,omitempty"`
	// Empty until the head (cwd, session id and title) is settled.
	Read lineMark `json:"read,omitzero"`
}
type tierEntry struct {
	Signature []int64  `json:"signature"`
	Speed     string   `json:"speed,omitempty"`
	Read      lineMark `json:"read,omitzero"`
}

// fileSignature is a regular file's modification time, size and inode.
func fileSignature(path string) ([]int64, bool) {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() {
		return nil, false
	}
	signature := []int64{info.ModTime().UnixNano(), info.Size(), 0}
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		signature[2] = int64(st.Ino)
	}
	return signature, true
}

// grown reports a file that kept its inode and size at least up to read;
// reverseLines then checks the bytes before read are unchanged.
func grown(old, signature []int64, read lineMark) bool {
	return read.End > 0 && len(old) == 3 && len(signature) == 3 && old[2] == signature[2] && read.End <= signature[1]
}

// tierCache reads a rollout's tier again only when the file changed. seen
// collects the entries still in use.
type tierCache struct {
	saved, seen map[string]tierEntry
	changed     bool
}

func (c *tierCache) read(ctx context.Context, path string) string {
	signature, ok := fileSignature(path)
	if !ok || c.saved == nil {
		return ""
	}
	entry, ok := c.seen[path]
	if !ok {
		entry, ok = c.saved[path]
	}
	if !ok || !slices.Equal(entry.Signature, signature) {
		next, done := tierEntry{Signature: signature}, false
		if ok && grown(entry.Signature, signature, entry.Read) {
			speed, found, end, err := codexRolloutTierFrom(ctx, path, entry.Read)
			if !found {
				speed = entry.Speed
			}
			next.Speed, next.Read, done = speed, end, err == nil
		}
		if !done {
			next.Speed, _, next.Read, _ = codexRolloutTierFrom(ctx, path, lineMark{})
		}
		entry = next
		c.changed = true
	}
	if ctx.Err() == nil {
		c.seen[path] = entry
	}
	return entry.Speed
}

// scanCache is import-cache.json in memory, shared by Scan and the session
// feed: one parsed session per Claude transcript and one tier per Codex
// rollout, each valid while its file keeps its modification time and size.
type scanCache struct {
	claude  map[string]cacheEntry
	tiers   tierCache
	changed bool
}

func loadScanCache(path string) *scanCache {
	var saved importCache
	if readJSON(path, &saved) != nil || saved.Version != importCacheVersion {
		saved = importCache{}
	}
	cache := &scanCache{claude: saved.Claude, tiers: tierCache{saved: saved.Codex, seen: map[string]tierEntry{}}}
	if cache.claude == nil {
		cache.claude = map[string]cacheEntry{}
	}
	if cache.tiers.saved == nil {
		cache.tiers.saved = map[string]tierEntry{}
	}
	return cache
}

// claudeIndex reads a project's sessions-index.json once, and only when a
// transcript needs parsing.
func claudeIndex(base string) func() map[string]map[string]any {
	var entries map[string]map[string]any
	return func() map[string]map[string]any {
		if entries == nil {
			var index struct {
				Entries []map[string]any `json:"entries"`
			}
			_ = readJSON(filepath.Join(base, "sessions-index.json"), &index)
			entries = map[string]map[string]any{}
			for _, e := range index.Entries {
				entries[str(e["sessionId"])] = e
			}
		}
		return entries
	}
}

// claudeSession reads one top-level transcript. ok is false for a sidechain
// or a path that is not a regular file. desktop reports the sessions whose
// Claude Desktop settings decide ultracode.
func claudeSession(ctx context.Context, source Source, path string, index func() map[string]map[string]any, cache *scanCache, desktop func(string) bool) (Session, bool, error) {
	stat, err := os.Stat(path)
	if err != nil {
		return Session{}, false, err
	}
	if !stat.Mode().IsRegular() {
		return Session{}, false, nil
	}
	sig, _ := fileSignature(path)
	id := strings.TrimSuffix(filepath.Base(path), ".jsonl")
	markers := !desktop(id)
	if old, ok := cache.claude[path]; ok && (old.Markers || !markers) {
		if slices.Equal(old.Signature, sig) {
			return old.Session, true, nil
		}
		if grown(old.Signature, sig, old.Read) {
			if read, err := claudeTranscriptFrom(ctx, path, old.Read, old.Markers); err == nil {
				s := old.Session
				read.over(&s)
				s.Updated = float64(stat.ModTime().UnixNano()) / 1e9
				cache.claude[path] = cacheEntry{sig, s, old.Markers, read.to}
				cache.changed = true
				return s, true, nil
			}
		}
	}
	entry := index()[id]
	cwd, title := str(entry["projectPath"]), str(entry["summary"])
	if title == "" {
		title = str(entry["firstPrompt"])
	}
	// The head is settled once the first user line with a cwd or the 100th
	// line was read; until then an appended line can still change it.
	sidechain, settled := false, false
	err = readLinesN(ctx, path, false, 100, func(line int, d map[string]any) error {
		if v := str(d["cwd"]); v != "" {
			cwd = v
		}
		if v := str(d["sessionId"]); v != "" {
			id = v
		}
		sidechain = sidechain || boolean(d["isSidechain"])
		settled = line == 99
		if str(d["type"]) == "user" {
			if title == "" {
				title = textBlocks(object(d["message"])["content"])
			}
			if cwd != "" {
				settled = true
				return errStop
			}
		}
		return nil
	})
	if err != nil || sidechain {
		return Session{}, false, err
	}
	s := makeSession(source, id, title, cwd, path, float64(stat.ModTime().UnixNano())/1e9)
	read, err := claudeTranscriptFrom(ctx, path, lineMark{}, markers)
	read.settings.apply(&s)
	if err != nil || !settled {
		read.to = lineMark{}
	}
	cache.claude[path] = cacheEntry{sig, s, markers, read.to}
	cache.changed = true
	return s, true, nil
}

// claudeTranscript reports whether path is a top-level transcript, which is
// all Scan reads; agent files and subagent folders are not cards.
func claudeTranscript(root, path string) (string, bool) {
	rel, ok := within(filepath.Join(root, "projects"), path)
	parts := strings.Split(rel, string(filepath.Separator))
	if !ok || len(parts) != 2 || !strings.HasSuffix(parts[1], ".jsonl") || strings.HasPrefix(parts[1], "agent-") {
		return "", false
	}
	return parts[0] + "\x00" + parts[1], true
}

func claudeFiles(ctx context.Context, source Source, cache *scanCache, desktop func(string) bool) (*fileSessions, error) {
	projects, err := os.ReadDir(filepath.Join(source.Root, "projects"))
	if err != nil {
		return nil, err
	}
	files := newFileSessions()
	for _, project := range projects {
		if !project.IsDir() {
			continue
		}
		base := filepath.Join(source.Root, "projects", project.Name())
		paths, err := filepath.Glob(filepath.Join(base, "*.jsonl"))
		if err != nil {
			return nil, err
		}
		index := claudeIndex(base)
		for _, path := range paths {
			order, ok := claudeTranscript(source.Root, path)
			if !ok {
				continue
			}
			s, ok, err := claudeSession(ctx, source, path, index, cache, desktop)
			if err != nil {
				return nil, err
			}
			if ok {
				files.put(path, order, s)
			}
		}
	}
	return files, nil
}

func claudeSessions(ctx context.Context, source Source, cache map[string]cacheEntry, metadata map[string]map[string]any) ([]Session, error) {
	files, err := claudeFiles(ctx, source, &scanCache{claude: cache}, func(id string) bool { return metadata[id] != nil })
	if err != nil {
		return nil, err
	}
	return files.all(), nil
}

func claudeMetadata(home string) map[string]map[string]any {
	paths, _ := filepath.Glob(filepath.Join(home, "Library/Application Support/Claude/claude-code-sessions/*/*/local_*.json"))
	result := map[string]map[string]any{}
	for _, path := range paths {
		var d map[string]any
		if readJSON(path, &d) != nil {
			continue
		}
		id := str(d["cliSessionId"])
		if id != "" && number(d["lastActivityAt"]) >= number(result[id]["lastActivityAt"]) {
			result[id] = d
		}
	}
	return result
}

type ImportResult struct {
	Sessions    []Session `json:"sessions"`
	Sources     []Source  `json:"sources"`
	Errors      []string  `json:"errors"`
	FailedRoots []string  `json:"failedRoots"`
}

// Scan reads every profile once through the same reader the session feed
// keeps open, so the feed's snapshot and later diffs always agree with it.
func (a *App) Scan(ctx context.Context) (ImportResult, error) {
	result := ImportResult{Sessions: []Session{}, Sources: []Source{}, Errors: []string{}, FailedRoots: []string{}}
	feed, err := a.loadFeed(ctx)
	if err != nil {
		return result, err
	}
	defer feed.close()
	status := feed.status()
	result.Sessions, result.Sources, result.Errors, result.FailedRoots = feed.snapshot(), status.Sources, status.Errors, status.FailedRoots
	return result, feed.saveCache()
}
