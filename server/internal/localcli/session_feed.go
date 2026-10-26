package localcli

import (
	"bufio"
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"runtime/debug"
	"slices"
	"sort"
	"strings"
	"syscall"
	"time"
)

// The session-feed action keeps one reader open for the app. Its first frame
// is a snapshot built by the same code as Scan; after that the app names the
// paths and profiles that changed and the feed answers each request with a
// diff of only the cards that changed. The feed watches nothing itself: the
// app owns FSEvents and kqueue, and the helper stays a reader.

const (
	feedInputLimit = 1 << 20
	feedPathLimit  = 4096
)

// Upserts and removals per output frame; a larger answer continues in further
// frames marked more, so every line stays well under the app's 2 MiB cap.
var feedFrameBudget = 1 << 20

var errCodexStoreMissing = errors.New("The Codex session store is unavailable")

type feedInput struct {
	Type     string   `json:"type"`
	Seq      int64    `json:"seq"`
	Paths    []string `json:"paths"`
	Codex    []string `json:"codex"`
	Rescan   []string `json:"rescan"`
	Discover bool     `json:"discover"`
}

// feedStatus is sent complete whenever any part of it changes. Homes are the
// folders whose profile entries the app watches for added profiles.
type feedStatus struct {
	Sources     []Source `json:"sources"`
	Errors      []string `json:"errors"`
	FailedRoots []string `json:"failedRoots"`
	Homes       []string `json:"homes"`
}

type feedFrame struct {
	Type    string            `json:"type"`
	Seq     int64             `json:"seq"`
	Upserts []json.RawMessage `json:"upserts"`
	Removed []string          `json:"removed"`
	Status  *feedStatus       `json:"status,omitempty"`
	More    bool              `json:"more"`
}

type fileID struct{ dev, ino uint64 }

func statID(path string) (fileID, error) {
	info, err := os.Stat(path)
	if err != nil {
		return fileID{}, err
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return fileID{}, errors.New("File identity is unavailable")
	}
	return fileID{uint64(st.Dev), uint64(st.Ino)}, nil
}

func within(base, path string) (string, bool) {
	rel, err := filepath.Rel(base, path)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return "", false
	}
	return rel, true
}

// fileSessions holds one session per transcript file. Several files can carry
// the same session id; as in Scan the newest file wins, and an equal time goes
// to the file Scan reads first. Deleting the winner falls back to the rest.
type fileSessions struct {
	byPath map[string]fileSession
	byID   map[string]map[string]struct{}
}

type fileSession struct {
	order   string
	session Session
}

func newFileSessions() *fileSessions {
	return &fileSessions{byPath: map[string]fileSession{}, byID: map[string]map[string]struct{}{}}
}

// put returns the session ids whose winner may have changed.
func (f *fileSessions) put(path, order string, s Session) []string {
	ids := []string{s.SessionID}
	if old, ok := f.drop(path); ok && old != s.SessionID {
		ids = append(ids, old)
	}
	f.byPath[path] = fileSession{order, s}
	if f.byID[s.SessionID] == nil {
		f.byID[s.SessionID] = map[string]struct{}{}
	}
	f.byID[s.SessionID][path] = struct{}{}
	return ids
}

func (f *fileSessions) drop(path string) (string, bool) {
	old, ok := f.byPath[path]
	if !ok {
		return "", false
	}
	delete(f.byPath, path)
	id := old.session.SessionID
	delete(f.byID[id], path)
	if len(f.byID[id]) == 0 {
		delete(f.byID, id)
	}
	return id, true
}

func (f *fileSessions) best(id string) (Session, bool) {
	var winner fileSession
	found := false
	for path := range f.byID[id] {
		candidate := f.byPath[path]
		if !found || candidate.session.Updated > winner.session.Updated ||
			candidate.session.Updated == winner.session.Updated && candidate.order < winner.order {
			winner, found = candidate, true
		}
	}
	return winner.session, found
}

// under lists the known files inside dir, or dir itself.
func (f *fileSessions) under(dir string) []string {
	var paths []string
	for path := range f.byPath {
		if path == dir || strings.HasPrefix(path, dir+string(filepath.Separator)) {
			paths = append(paths, path)
		}
	}
	return paths
}

// all returns every file's session in Scan's reading order.
func (f *fileSessions) all() []Session {
	files := make([]fileSession, 0, len(f.byPath))
	for _, file := range f.byPath {
		files = append(files, file)
	}
	sort.Slice(files, func(i, j int) bool { return files[i].order < files[j].order })
	result := make([]Session, 0, len(files))
	for _, file := range files {
		result = append(result, file.session)
	}
	return result
}

// codexStore keeps one read-only connection to a profile's state_5.sqlite.
// PRAGMA data_version moves only when another connection commits, so an idle
// check costs one pragma. A change compares every row's (id, updated_at_ms,
// archived) with the last read and fetches only the rows that differ, so a
// row committed late or with an old timestamp is never skipped.
type codexStore struct {
	path     string
	db       *sql.DB
	conn     *sql.Conn
	file     fileID
	version  int64
	query    codexQuery
	stamps   map[string]codexStamp
	sessions map[string]Session
	compares uint64
	queries  int
	// Rollout tiers are read for the newest codexTierRows threads at load and
	// for changed rows at least as new as the oldest of them.
	tiers     *tierCache
	tierFloor float64
}

type codexStamp struct {
	updated  float64
	archived bool
	// The compare that last saw this row; older rows were deleted.
	seen uint64
}

func (c *codexStore) close() {
	if c.conn != nil {
		_ = c.conn.Close()
	}
	if c.db != nil {
		_ = c.db.Close()
	}
	c.conn, c.db = nil, nil
}

func (c *codexStore) dataVersion(ctx context.Context) (int64, error) {
	var version int64
	err := c.conn.QueryRowContext(ctx, "PRAGMA data_version").Scan(&version)
	return version, err
}

// load opens the database and reads every row. A failed load keeps the
// previous rows.
func (c *codexStore) load(ctx context.Context, source Source) error {
	c.close()
	file, err := statID(c.path)
	if err != nil {
		return errCodexStoreMissing
	}
	db, err := openReadDB(c.path)
	if err != nil {
		return err
	}
	conn, err := db.Conn(ctx)
	if err != nil {
		_ = db.Close()
		return err
	}
	c.db, c.conn, c.file = db, conn, file
	cols, err := tableColumns(ctx, conn, "threads")
	if err != nil {
		return err
	}
	query, err := newCodexQuery(cols)
	if err != nil {
		return err
	}
	version, err := c.dataVersion(ctx)
	if err != nil {
		return err
	}
	stamps, sessions, floor := map[string]codexStamp{}, map[string]Session{}, 0.0
	err = c.rows(ctx, query, "SELECT "+strings.Join(query.exprs, ",")+" FROM threads ORDER BY updated_at DESC", nil, func(d map[string]any) {
		id := str(d["id"])
		if _, seen := stamps[id]; seen {
			return
		}
		stamps[id] = codexStamp{number(d[query.stamp]), boolean(d["archived"]), c.compares}
		if s, ok := codexRowSession(source, d); ok {
			if len(sessions) < codexTierRows {
				s.Speed = c.tiers.read(ctx, s.Path)
				if len(sessions) == codexTierRows-1 {
					floor = number(d[query.stamp])
				}
			}
			sessions[id] = s
		}
	})
	if err != nil {
		return err
	}
	c.query, c.version, c.stamps, c.sessions, c.tierFloor = query, version, stamps, sessions, floor
	return nil
}

// rows runs one query and closes its result set before returning, so the
// connection never holds a read snapshot that would stop a WAL reset.
func (c *codexStore) rows(ctx context.Context, query codexQuery, statement string, args []any, visit func(map[string]any)) error {
	c.queries++
	rows, err := c.conn.QueryContext(ctx, statement, args...)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		d, err := query.scan(rows)
		if err != nil {
			return err
		}
		visit(d)
	}
	return rows.Err()
}

// check returns the ids whose rows changed. force skips the data_version
// shortcut, for a rescan or a moved rollout file. The threads of rollouts
// are fetched again too: a rollout can gain a settings event, and so a new
// tier, without its row changing.
func (c *codexStore) check(ctx context.Context, source Source, force bool, rollouts map[string]bool) (map[string]bool, error) {
	file, err := statID(c.path)
	if err != nil {
		return nil, errCodexStoreMissing
	}
	touched := map[string]bool{}
	if c.conn == nil || file != c.file {
		// A replaced database keeps old pages on the old inode; reconnect.
		for id := range c.sessions {
			touched[id] = true
		}
		if err := c.load(ctx, source); err != nil {
			return touched, err
		}
		for id := range c.sessions {
			touched[id] = true
		}
		return touched, nil
	}
	version, err := c.dataVersion(ctx)
	if err != nil {
		return nil, err
	}
	if version == c.version && !force && len(rollouts) == 0 {
		return touched, nil
	}
	archived := "0"
	if c.query.archived {
		archived = "archived"
	}
	// Rows are compared in place and scanned into plain values: this runs on
	// every commit, over every thread the profile has.
	c.compares++
	c.queries++
	rows, err := c.conn.QueryContext(ctx, "SELECT id,"+c.query.stamp+","+archived+" FROM threads")
	if err != nil {
		return nil, err
	}
	var changed []string
	seen := 0
	for rows.Next() {
		var id string
		var updated, flag any
		if err := rows.Scan(&id, &updated, &flag); err != nil {
			rows.Close()
			return nil, err
		}
		stamp, ok := c.stamps[id]
		if ok && stamp.seen != c.compares {
			seen++
			stamp.seen = c.compares
			c.stamps[id] = stamp
		}
		// A changed row keeps its old stamp until its fetch succeeds.
		if !ok || stamp.updated != number(updated) || stamp.archived != boolean(flag) {
			changed = append(changed, id)
		}
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return nil, err
	}
	if version != c.version {
		// Codex can rewrite a recent thread's title or settings without
		// moving its timestamp; fetch the threads touched in the last hour.
		recent := float64(time.Now().Add(-time.Hour).UnixMilli())
		if c.query.stamp == "updated_at" {
			recent /= 1000
		}
		listed := map[string]bool{}
		for _, id := range changed {
			listed[id] = true
		}
		for id, stamp := range c.stamps {
			if stamp.updated >= recent && !listed[id] {
				changed = append(changed, id)
			}
		}
	}
	if len(rollouts) > 0 {
		for id, s := range c.sessions {
			if rollouts[s.Path] && !slices.Contains(changed, id) {
				changed = append(changed, id)
			}
		}
	}
	if seen < len(c.stamps) {
		for id, stamp := range c.stamps {
			if stamp.seen == c.compares {
				continue
			}
			delete(c.stamps, id)
			if _, shown := c.sessions[id]; shown {
				delete(c.sessions, id)
				touched[id] = true
			}
		}
	}
	sort.Strings(changed)
	for start := 0; start < len(changed); start += 256 {
		batch := changed[start:min(start+256, len(changed))]
		args := make([]any, len(batch))
		fetched := map[string]bool{}
		for i, id := range batch {
			args[i] = id
		}
		statement := "SELECT " + strings.Join(c.query.exprs, ",") + " FROM threads WHERE id IN (?" + strings.Repeat(",?", len(batch)-1) + ")"
		err = c.rows(ctx, c.query, statement, args, func(d map[string]any) {
			id := str(d["id"])
			fetched[id] = true
			c.stamps[id] = codexStamp{number(d[c.query.stamp]), boolean(d["archived"]), c.compares}
			_, shown := c.sessions[id]
			if s, ok := codexRowSession(source, d); ok {
				if number(d[c.query.stamp]) >= c.tierFloor || rollouts[s.Path] {
					s.Speed = c.tiers.read(ctx, s.Path)
				}
				c.sessions[id] = s
				touched[id] = true
			} else if shown {
				delete(c.sessions, id)
				touched[id] = true
			}
		})
		if err != nil {
			return touched, err
		}
		// A row deleted after the compare goes now.
		for _, id := range batch {
			if !fetched[id] {
				delete(c.stamps, id)
				if _, shown := c.sessions[id]; shown {
					delete(c.sessions, id)
					touched[id] = true
				}
			}
		}
	}
	c.version = version
	return touched, nil
}

// desktopTitles are Claude desktop's local_*.json files in one home. Like
// claudeMetadata, the record with the latest lastActivityAt names a session;
// an equal time goes to the file read last.
type desktopTitles struct {
	dir    string
	byPath map[string]desktopTitle
	byID   map[string]map[string]struct{}
}

type desktopTitle struct {
	id, title, order string
	at               float64
	// The local_*.json record, for its model, effort and ultracode settings.
	meta map[string]any
}

func desktopTitlesDir(home string) string {
	return filepath.Join(home, "Library/Application Support/Claude/claude-code-sessions")
}

func loadDesktopTitles(home string) *desktopTitles {
	d := &desktopTitles{dir: desktopTitlesDir(home), byPath: map[string]desktopTitle{}, byID: map[string]map[string]struct{}{}}
	d.relist(".")
	return d
}

func (d *desktopTitles) best(id string) (desktopTitle, bool) {
	var winner desktopTitle
	found := false
	for path := range d.byID[id] {
		candidate := d.byPath[path]
		if candidate.at < 0 {
			continue
		}
		if !found || candidate.at > winner.at || candidate.at == winner.at && candidate.order > winner.order {
			winner, found = candidate, true
		}
	}
	return winner, found
}

// has reports a session with Claude desktop settings; nil has none.
func (d *desktopTitles) has(id string) bool {
	if d == nil {
		return false
	}
	_, ok := d.best(id)
	return ok
}

func (d *desktopTitles) drop(path string) string {
	old, ok := d.byPath[path]
	if !ok {
		return ""
	}
	delete(d.byPath, path)
	delete(d.byID[old.id], path)
	if len(d.byID[old.id]) == 0 {
		delete(d.byID, old.id)
	}
	return old.id
}

// update re-reads one file and returns the session ids it may have renamed.
func (d *desktopTitles) update(path string) []string {
	ids := []string{d.drop(path)}
	rel, ok := within(d.dir, path)
	parts := strings.Split(rel, string(filepath.Separator))
	if !ok || len(parts) != 3 {
		return ids
	}
	if matched, _ := filepath.Match("local_*.json", parts[2]); !matched {
		return ids
	}
	var raw map[string]any
	if readJSON(path, &raw) != nil {
		return ids
	}
	id := str(raw["cliSessionId"])
	if id == "" {
		return ids
	}
	d.byPath[path] = desktopTitle{id: id, title: str(raw["title"]), at: number(raw["lastActivityAt"]), order: strings.Join(parts, "\x00"), meta: raw}
	if d.byID[id] == nil {
		d.byID[id] = map[string]struct{}{}
	}
	d.byID[id][path] = struct{}{}
	return append(ids, id)
}

// relist re-reads every metadata file under rel, a path inside the folder.
func (d *desktopTitles) relist(rel string) []string {
	base := filepath.Join(d.dir, rel)
	var ids []string
	for path := range d.byPath {
		if path == base || strings.HasPrefix(path, base+string(filepath.Separator)) || rel == "." {
			ids = append(ids, d.drop(path))
		}
	}
	depth := 0
	if rel != "." {
		depth = len(strings.Split(rel, string(filepath.Separator)))
	}
	if depth > 3 {
		return ids
	}
	pattern := base
	for range 2 - min(depth, 2) {
		pattern = filepath.Join(pattern, "*")
	}
	if depth < 3 {
		pattern = filepath.Join(pattern, "local_*.json")
	}
	paths, _ := filepath.Glob(pattern)
	for _, path := range paths {
		ids = append(ids, d.update(path)...)
	}
	return ids
}

// feedSource is one profile's reader state. A read error keeps the previous
// sessions, the same rule the app applies to failed roots.
type feedSource struct {
	source Source
	err    error
	codex  *codexStore
	files  *fileSessions
}

func (s *feedSource) close() {
	if s.codex != nil {
		s.codex.close()
	}
}

// wantsDatabase reports how this Codex profile stores threads on disk now.
func (s *feedSource) wantsDatabase() bool {
	return s.source.Provider == "Codex" && isFile(filepath.Join(s.source.Root, "state_5.sqlite"))
}

func (s *feedSource) settled() bool {
	return s.err == nil && (s.source.Provider == "Claude" && s.files != nil ||
		s.source.Provider == "Codex" && (s.codex != nil) == s.wantsDatabase() && (s.codex != nil || s.files != nil))
}

// read re-reads the whole profile. titles are the Claude desktop records in
// the profile's home.
func (s *feedSource) read(ctx context.Context, cache *scanCache, titles *desktopTitles) error {
	var err error
	switch {
	case s.source.Provider == "Claude":
		var files *fileSessions
		if files, err = claudeFiles(ctx, s.source, cache, titles.has); err == nil {
			s.files = files
		}
	case s.wantsDatabase():
		if s.codex == nil {
			s.codex = &codexStore{path: filepath.Join(s.source.Root, "state_5.sqlite"), stamps: map[string]codexStamp{}, sessions: map[string]Session{}}
		}
		s.codex.tiers = &cache.tiers
		if err = s.codex.load(ctx, s.source); err == nil {
			s.files = nil
		}
	default:
		var files *fileSessions
		if files, err = codexRolloutFiles(ctx, s.source); err == nil {
			s.close()
			s.codex, s.files = nil, files
		}
	}
	s.err = err
	return err
}

func (s *feedSource) ids() []string {
	var ids []string
	if s.codex != nil {
		for id := range s.codex.sessions {
			ids = append(ids, id)
		}
	} else if s.files != nil {
		for id := range s.files.byID {
			ids = append(ids, id)
		}
	}
	return ids
}

func (s *feedSource) count() int {
	if s.codex != nil {
		return len(s.codex.sessions)
	}
	if s.files != nil {
		return len(s.files.byID)
	}
	return 0
}

// session is the card Scan would show for id, with Claude desktop titles.
func (s *feedSource) session(id string, titles *desktopTitles) (Session, bool) {
	if s.codex != nil {
		value, ok := s.codex.sessions[id]
		return value, ok
	}
	if s.files == nil {
		return Session{}, false
	}
	value, ok := s.files.best(id)
	if ok && titles != nil {
		meta, found := titles.best(id)
		if found && meta.title != "" {
			value.Title = titleFor(meta.title)
		}
		claudeDesktopSettings(&value, meta.meta)
	}
	return value, ok
}

func (s *feedSource) sessions(titles *desktopTitles) []Session {
	result := []Session{}
	for _, id := range s.ids() {
		if value, ok := s.session(id, titles); ok {
			result = append(result, value)
		}
	}
	return result
}

type feedRef struct{ source, id string }

type sessionFeed struct {
	app          *App
	sources      []*feedSource
	byID         map[string]*feedSource
	saved        []string
	homes        []string
	cache        *scanCache
	cacheSavedAt time.Time
	titles       map[string]*desktopTitles
	sent         map[string]Session
	last         *feedStatus
	// A Codex database disappeared; re-run profile discovery.
	rediscover bool
}

func (a *App) loadFeed(ctx context.Context) (*sessionFeed, error) {
	f := &sessionFeed{app: a, byID: map[string]*feedSource{}, cache: loadScanCache(filepath.Join(a.Config.Support, "import-cache.json")),
		titles: map[string]*desktopTitles{}, sent: map[string]Session{}}
	sources, saved, err := a.sources()
	if err != nil {
		return nil, err
	}
	f.saved, f.homes = saved, a.homes()
	for _, source := range sources {
		feed := &feedSource{source: source}
		f.sources = append(f.sources, feed)
		f.byID[source.ID] = feed
		if err := ctx.Err(); err != nil {
			f.close()
			return nil, err
		}
		_ = feed.read(ctx, f.cache, f.titlesFor(feed))
		if err := ctx.Err(); err != nil {
			f.close()
			return nil, err
		}
	}
	return f, nil
}

func (f *sessionFeed) close() {
	for _, source := range f.sources {
		source.close()
	}
}

func (f *sessionFeed) saveCache() error {
	if !f.cache.changed && !f.cache.tiers.changed {
		return nil
	}
	f.cache.changed, f.cache.tiers.changed, f.cacheSavedAt = false, false, time.Now()
	return saveJSON(filepath.Join(f.app.Config.Support, "import-cache.json"), importCache{Version: importCacheVersion, Claude: f.cache.claude, Codex: f.cache.tiers.seen})
}

func (f *sessionFeed) titlesFor(source *feedSource) *desktopTitles {
	if source.source.Provider != "Claude" {
		return nil
	}
	home := filepath.Dir(source.source.Root)
	if f.titles[home] == nil {
		f.titles[home] = loadDesktopTitles(home)
	}
	return f.titles[home]
}

// snapshot is every card, newest first, and records them as sent.
func (f *sessionFeed) snapshot() []Session {
	result := []Session{}
	f.sent = map[string]Session{}
	for _, source := range f.sources {
		for _, s := range source.sessions(f.titlesFor(source)) {
			result = append(result, s)
			f.sent[s.ID] = s
		}
	}
	sort.Slice(result, func(i, j int) bool {
		if result[i].Updated == result[j].Updated {
			return result[i].ID < result[j].ID
		}
		return result[i].Updated > result[j].Updated
	})
	return result
}

func (f *sessionFeed) status() feedStatus {
	status := feedStatus{Sources: []Source{}, Errors: []string{}, FailedRoots: []string{}, Homes: f.homes}
	discovered := map[string]bool{}
	for _, source := range f.sources {
		discovered[source.source.Root] = true
	}
	for _, raw := range f.saved {
		path, _ := canonical(raw, f.app.Config.Home)
		if !discovered[path] {
			status.FailedRoots = append(status.FailedRoots, path)
			status.Errors = append(status.Errors, "Profile folder is unavailable or has no session store: "+raw)
		}
	}
	for _, source := range f.sources {
		value := source.source
		value.Count = 0
		if source.err != nil {
			status.Errors = append(status.Errors, value.Label+": "+source.err.Error())
			status.FailedRoots = append(status.FailedRoots, value.Root)
		} else {
			value.Count = source.count()
		}
		status.Sources = append(status.Sources, value)
	}
	return status
}

func touch(touched map[string]feedRef, source *feedSource, ids ...string) {
	for _, id := range ids {
		if id != "" {
			touched[source.source.ID+":"+id] = feedRef{source.source.ID, id}
		}
	}
}

// reread reads a whole profile again and touches every card before and after.
func (f *sessionFeed) reread(ctx context.Context, source *feedSource, touched map[string]feedRef) {
	touch(touched, source, source.ids()...)
	_ = source.read(ctx, f.cache, f.titlesFor(source))
	touch(touched, source, source.ids()...)
}

func (f *sessionFeed) discover(ctx context.Context, touched map[string]feedRef) error {
	sources, saved, err := f.app.sources()
	if err != nil {
		return err
	}
	f.saved, f.homes = saved, f.app.homes()
	next, byID := []*feedSource{}, map[string]*feedSource{}
	for _, value := range sources {
		source := f.byID[value.ID]
		if source == nil {
			source = &feedSource{source: value}
			f.reread(ctx, source, touched)
		} else if source.source.Label != value.Label || !reflect.DeepEqual(source.source.Backend, value.Backend) || !source.settled() {
			touch(touched, source, source.ids()...)
			source.source = value
			f.reread(ctx, source, touched)
		}
		next = append(next, source)
		byID[value.ID] = source
	}
	for _, source := range f.sources {
		if byID[source.source.ID] == nil {
			touch(touched, source, source.ids()...)
			source.close()
		}
	}
	f.sources, f.byID = next, byID
	return ctx.Err()
}

// codex re-checks one Codex profile after its database or rollouts changed.
func (f *sessionFeed) codex(ctx context.Context, source *feedSource, force bool, touched map[string]feedRef, rollouts map[string]bool) {
	if !source.settled() || source.codex == nil {
		f.reread(ctx, source, touched)
		if errors.Is(source.err, errCodexStoreMissing) {
			f.rediscover = true
		}
		return
	}
	ids, err := source.codex.check(ctx, source.source, force, rollouts)
	for id := range ids {
		touch(touched, source, id)
	}
	source.err = err
	if errors.Is(err, errCodexStoreMissing) {
		f.rediscover = true
	}
}

// path re-reads what one changed path can affect in a settled profile.
func (f *sessionFeed) path(ctx context.Context, source *feedSource, path string, touched map[string]feedRef) {
	if source.source.Provider == "Claude" {
		rel, ok := within(filepath.Join(source.source.Root, "projects"), path)
		parts := strings.Split(rel, string(filepath.Separator))
		switch {
		case !ok:
		case rel == ".":
			f.reread(ctx, source, touched)
		case len(parts) == 1:
			// A project folder was added, moved or removed: decide by listing it.
			paths := source.files.under(path)
			matches, _ := filepath.Glob(filepath.Join(path, "*.jsonl"))
			for _, file := range append(paths, matches...) {
				f.claudeFile(ctx, source, file, touched)
			}
		default:
			f.claudeFile(ctx, source, path, touched)
		}
		return
	}
	folder, _, ok := codexRolloutOrder(source.source.Root, path)
	if !ok {
		return
	}
	known := source.files.under(path)
	if info, err := os.Stat(path); err == nil && info.IsDir() {
		_ = filepath.WalkDir(path, func(file string, d os.DirEntry, err error) error {
			if err == nil && !d.IsDir() && strings.HasSuffix(file, ".jsonl") {
				known = append(known, file)
			}
			return nil
		})
	} else if strings.HasSuffix(path, ".jsonl") {
		known = append(known, path)
	}
	for _, file := range known {
		s, found, err := codexRolloutSession(ctx, source.source, folder, file)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			source.err = err
			return
		}
		if !found {
			id, _ := source.files.drop(file)
			touch(touched, source, id)
			continue
		}
		_, order, _ := codexRolloutOrder(source.source.Root, file)
		touch(touched, source, source.files.put(file, order, s)...)
	}
}

func (f *sessionFeed) claudeFile(ctx context.Context, source *feedSource, path string, touched map[string]feedRef) {
	order, ok := claudeTranscript(source.source.Root, path)
	if !ok {
		return
	}
	s, found, err := claudeSession(ctx, source.source, path, claudeIndex(filepath.Dir(path)), f.cache, f.titlesFor(source).has)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		source.err = err
		return
	}
	if !found {
		if _, cached := f.cache.claude[path]; cached && errors.Is(err, os.ErrNotExist) {
			delete(f.cache.claude, path)
			f.cache.changed = true
		}
		id, _ := source.files.drop(path)
		touch(touched, source, id)
		return
	}
	touch(touched, source, source.files.put(path, order, s)...)
}

// metadata re-reads Claude desktop titles under one home.
func (f *sessionFeed) metadata(home, path string, touched map[string]feedRef) {
	titles := f.titles[home]
	if titles == nil {
		return
	}
	rel, ok := within(titles.dir, path)
	if !ok {
		return
	}
	var ids []string
	if parts := strings.Split(rel, string(filepath.Separator)); len(parts) == 3 && strings.HasSuffix(rel, ".json") {
		ids = titles.update(path)
	} else {
		ids = titles.relist(rel)
	}
	for _, source := range f.sources {
		if source.source.Provider == "Claude" && filepath.Dir(source.source.Root) == home {
			touch(touched, source, ids...)
		}
	}
}

// route finds the profile or desktop-title home a path belongs to. Paths
// outside every known folder are ignored.
func (f *sessionFeed) route(path string) (*feedSource, string) {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path || strings.ContainsRune(path, 0) {
		return nil, ""
	}
	var best *feedSource
	for _, source := range f.sources {
		if _, ok := within(source.source.Root, path); ok && (best == nil || len(source.source.Root) > len(best.source.Root)) {
			best = source
		}
	}
	if best != nil {
		return best, ""
	}
	for _, source := range f.sources {
		home := filepath.Dir(source.source.Root)
		if _, ok := within(desktopTitlesDir(home), path); ok && source.source.Provider == "Claude" {
			f.titlesFor(source)
			return nil, home
		}
	}
	return nil, ""
}

// apply handles one request from the app and returns the cards it touched.
func (f *sessionFeed) apply(ctx context.Context, input feedInput) (map[string]feedRef, error) {
	touched := map[string]feedRef{}
	if input.Discover {
		if err := f.discover(ctx, touched); err != nil {
			return nil, err
		}
	}
	rescan, codex := map[*feedSource]bool{}, map[*feedSource]bool{}
	for _, id := range input.Rescan {
		if source := f.byID[id]; source != nil {
			rescan[source] = true
		}
	}
	for _, id := range input.Codex {
		if source := f.byID[id]; source != nil && source.source.Provider == "Codex" && !rescan[source] {
			codex[source] = true
		}
	}
	for _, source := range f.sources {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		switch {
		case rescan[source] && source.codex != nil && source.settled():
			// A Codex rescan compares every row; it does not re-read titles.
			f.codex(ctx, source, true, touched, nil)
		case rescan[source]:
			f.reread(ctx, source, touched)
		case codex[source]:
			f.codex(ctx, source, false, touched, nil)
		}
	}
	moved := map[*feedSource]map[string]bool{}
	for _, path := range input.Paths {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		source, home := f.route(path)
		switch {
		case source != nil && rescan[source]:
		case source != nil && !source.settled():
			// A profile that failed or changed format is read whole, once.
			rescan[source] = true
			f.reread(ctx, source, touched)
		case source != nil && source.codex != nil:
			// Archive moves and deletions also change rows; compare them all
			// once, after every path is known.
			if _, _, ok := codexRolloutOrder(source.source.Root, path); ok {
				if moved[source] == nil {
					moved[source] = map[string]bool{}
				}
				moved[source][path] = true
			}
		case source != nil:
			f.path(ctx, source, path, touched)
		case home != "":
			f.metadata(home, path, touched)
		}
	}
	for _, source := range f.sources {
		if paths := moved[source]; paths != nil && !rescan[source] {
			f.codex(ctx, source, true, touched, paths)
		}
	}
	if f.rediscover {
		f.rediscover = false
		if err := f.discover(ctx, touched); err != nil {
			return nil, err
		}
	}
	return touched, ctx.Err()
}

func sameSession(a, b Session) bool {
	backend := reflect.DeepEqual(a.Backend, b.Backend)
	a.Backend, b.Backend = nil, nil
	return backend && a == b
}

// diff sends a card only when its encoded value changed.
func (f *sessionFeed) diff(touched map[string]feedRef) ([]Session, []string) {
	keys := make([]string, 0, len(touched))
	for key := range touched {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	upserts, removed := []Session{}, []string{}
	for _, key := range keys {
		ref := touched[key]
		var current Session
		found := false
		if source := f.byID[ref.source]; source != nil {
			current, found = source.session(ref.id, f.titlesFor(source))
		}
		old, sent := f.sent[key]
		switch {
		case found && (!sent || !sameSession(old, current)):
			upserts = append(upserts, current)
			f.sent[key] = current
		case !found && sent:
			removed = append(removed, key)
			delete(f.sent, key)
		}
	}
	return upserts, removed
}

// changedStatus returns the status when it differs from the last one sent.
func (f *sessionFeed) changedStatus() *feedStatus {
	status := f.status()
	if f.last != nil && reflect.DeepEqual(*f.last, status) {
		return nil
	}
	f.last = &status
	return &status
}

func writeFeed(output io.Writer, kind string, seq int64, upserts []Session, removed []string, status *feedStatus) error {
	frame := feedFrame{Type: kind, Seq: seq, Upserts: []json.RawMessage{}, Removed: []string{}}
	size := 0
	flush := func(more bool) error {
		frame.More = more
		data, err := json.Marshal(frame)
		if err != nil {
			return err
		}
		if writer, ok := output.(interface{ SetWriteDeadline(time.Time) error }); ok {
			if err := writer.SetWriteDeadline(time.Now().Add(20 * time.Second)); err != nil {
				return errors.New("Session feed output cannot enforce its write deadline")
			}
		}
		data = append(data, '\n')
		if n, err := output.Write(data); err != nil || n != len(data) {
			return errors.New("Session feed output closed")
		}
		frame.Upserts, frame.Removed, size = []json.RawMessage{}, []string{}, 0
		return nil
	}
	for _, s := range upserts {
		raw, err := json.Marshal(s)
		if err != nil {
			return err
		}
		if size > 0 && size+len(raw) > feedFrameBudget {
			if err := flush(true); err != nil {
				return err
			}
		}
		frame.Upserts = append(frame.Upserts, raw)
		size += len(raw) + 1
	}
	for _, id := range removed {
		if size > 0 && size+len(id)+3 > feedFrameBudget {
			if err := flush(true); err != nil {
				return err
			}
		}
		frame.Removed = append(frame.Removed, id)
		size += len(id) + 3
	}
	frame.Status = status
	return flush(false)
}

func parseFeedInput(line []byte) (feedInput, error) {
	var input feedInput
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&input) != nil || decoder.Decode(new(any)) != io.EOF || input.Type != "changed" || input.Seq <= 0 {
		return input, errors.New("Invalid session feed request")
	}
	if len(input.Paths) > feedPathLimit || len(input.Codex) > 256 || len(input.Rescan) > 256 {
		return input, errors.New("The session feed request named too many paths")
	}
	return input, nil
}

// SessionFeed streams a snapshot and then one diff per request until the app
// closes its input. It reads only; every watch lives in the app.
func (a *App) SessionFeed(ctx context.Context, input io.ReadCloser, output io.Writer) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	closeInput := context.AfterFunc(ctx, func() { _ = input.Close() })
	defer closeInput()
	f, err := a.loadFeed(ctx)
	if err != nil {
		return err
	}
	defer f.close()
	defer func() { _ = f.saveCache() }()
	status := f.status()
	f.last = &status
	if err := writeFeed(output, "snapshot", 0, f.snapshot(), nil, &status); err != nil {
		return err
	}
	_ = f.saveCache()
	// The snapshot's buffers are garbage now; return them before idling.
	debug.FreeOSMemory()
	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 64<<10), feedInputLimit)
	for scanner.Scan() {
		request, err := parseFeedInput(scanner.Bytes())
		if err != nil {
			return err
		}
		touched, err := f.apply(ctx, request)
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		upserts, removed := f.diff(touched)
		if err := writeFeed(output, "diff", request.Seq, upserts, removed, f.changedStatus()); err != nil {
			return err
		}
		if time.Since(f.cacheSavedAt) >= 30*time.Second {
			_ = f.saveCache()
		}
	}
	if err := scanner.Err(); err != nil && ctx.Err() == nil {
		return errors.New("Session feed input exceeded its limit or closed unexpectedly")
	}
	return nil
}
