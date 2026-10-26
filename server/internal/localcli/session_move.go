package localcli

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/klauspost/compress/zstd"
)

// session-move continues a local session under another profile of the same
// provider. Neither CLI resumes a transcript by path from another profile, so
// the files are copied to the same relative paths and the same session id is
// resumed there. The source copy is fenced so Camp never runs it again.

type sessionMoveRequest struct {
	MoveID    string `json:"moveID"`
	AttemptID string `json:"attemptID"`
	From      struct {
		Provider  string `json:"provider"`
		Root      string `json:"root"`
		SessionID string `json:"sessionID"`
	} `json:"from"`
	To struct {
		Root string `json:"root"`
	} `json:"to"`
	StripEncrypted bool `json:"stripEncrypted"`
}

type SessionMoveEnd struct {
	ID       string `json:"id"`
	SourceID string `json:"sourceID"`
	Root     string `json:"root"`
	Path     string `json:"path,omitempty"`
}

// MovedFile is one file of the receipt. Path is relative to both profiles.
// Mode is cloned or copied (written), unchanged (already current) or
// stripped (rewritten without encrypted reasoning).
type MovedFile struct {
	Path  string `json:"path"`
	Bytes int64  `json:"bytes"`
	Mode  string `json:"mode"`
}

type SessionMoveReceipt struct {
	MoveID           string         `json:"moveID"`
	Provider         string         `json:"provider"`
	SessionID        string         `json:"sessionID"`
	From             SessionMoveEnd `json:"from"`
	To               SessionMoveEnd `json:"to"`
	Files            []MovedFile    `json:"files"`
	Children         []string       `json:"children"`
	AttemptRecorded  bool           `json:"attemptRecorded"`
	AttemptHadOutput bool           `json:"attemptHadOutput"`
	StrippedItems    int            `json:"strippedItems"`
}

var (
	errMoveConflict = errors.New("The other account already has a different copy of this session. Camp kept both and moved nothing")
	errMoveChanged  = errors.New("The session changed while it was being moved. Try again")
	errMoveWriting  = errors.New("The session is still being written. Try again when its turn ends")
)

const maxMoveFiles = 20000

func (a *App) sessionMove(ctx context.Context, input io.Reader) (any, error) {
	var in sessionMoveRequest
	decoder := json.NewDecoder(io.LimitReader(input, 64<<10+1))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&in) != nil || decoder.Decode(new(any)) != io.EOF {
		return nil, errors.New("Invalid session move request")
	}
	provider, id := in.From.Provider, in.From.SessionID
	if !installUUID(in.MoveID) || in.AttemptID != "" && !installUUID(in.AttemptID) || provider != "Codex" && provider != "Claude" || !validSessionID(id) || id == "." || id == ".." ||
		!filepath.IsAbs(in.From.Root) || !filepath.IsAbs(in.To.Root) {
		return nil, errors.New("Invalid session move request")
	}
	from, err := canonical(in.From.Root, a.Config.Home)
	if err != nil {
		return nil, errors.New("Restore the session's profile before moving it")
	}
	to, err := canonical(in.To.Root, a.Config.Home)
	if err != nil {
		return nil, errors.New("Choose another signed-in profile")
	}
	if from == to || under(from, to) || under(to, from) {
		return nil, errors.New("Choose another profile to continue on")
	}
	sources, _, err := a.sources()
	if err != nil {
		return nil, err
	}
	known := func(root string) bool {
		if record, err := readProviderRecord(root); err != nil || record != nil || campWrittenConfig(root) {
			return false
		}
		for _, s := range sources {
			if s.Root == root && s.Provider == provider {
				return true
			}
		}
		return false
	}
	if !known(from) || !known(to) {
		return nil, errors.New("Both profiles must be Camp profiles of the same provider. Model provider profiles don't take part")
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	locks, err := a.sessionLocks()
	if err != nil {
		return nil, err
	}
	defer locks.close()
	fromKey, toKey := provider+":"+from+":"+id, provider+":"+to+":"+id
	if err := locks.acquireForMove(fromKey, in.MoveID); err != nil {
		return nil, err
	}
	if err := locks.acquireForMove(toKey, anyMove); err != nil {
		return nil, err
	}
	rerun := readMoveFence(locks.files[fromKey]) == in.MoveID
	if in.StripEncrypted && !rerun {
		return nil, errors.New("Move the session before retrying it without encrypted history")
	}

	plan := movePlan{provider: provider, id: id, from: from, to: to, rerun: rerun, strip: in.StripEncrypted}
	if provider == "Codex" {
		err = plan.codexFiles(ctx)
	} else {
		err = plan.claudeFiles()
	}
	if err != nil {
		return nil, err
	}
	// A re-run finds the source fenced by this move: the first run copied it
	// before fencing, and Camp never runs that copy again. A CLI that still
	// has it open doesn't stop the move from finishing; the copy still checks
	// that the source ends with a whole line and doesn't change.
	if !a.isolated {
		if !rerun {
			if err := a.assertAvailable(ctx, Session{Provider: provider, Root: from, SessionID: id, Path: plan.main}); err != nil {
				return nil, err
			}
		}
		if err := a.assertAvailable(ctx, Session{Provider: provider, Root: to, SessionID: id}); err != nil {
			return nil, err
		}
	}
	ids := append([]string{id}, plan.children...)
	if provider == "Codex" {
		// Codex's own writer fence: a running app-server or exec holds it
		// for every thread it writes, and its rollout compressor checks it.
		for _, home := range []string{from, to} {
			writers, err := lockCodexWriters(ctx, home, ids)
			if err != nil {
				if home == from && rerun && errors.Is(err, errCodexWriterBusy) {
					continue
				}
				return nil, err
			}
			defer writers.release()
		}
	}
	receipt, err := plan.run(ctx, in.AttemptID)
	if err != nil {
		return nil, err
	}
	if provider == "Codex" && in.StripEncrypted {
		stripped := []string{}
		for _, file := range receipt.Files {
			if thread := rolloutThread(filepath.Base(file.Path)); file.Mode == "stripped" && thread != "" && !slices.Contains(stripped, thread) {
				stripped = append(stripped, thread)
			}
		}
		if err := resetCodexHistory(ctx, to, stripped); err != nil {
			return nil, err
		}
	}
	if provider == "Claude" {
		if err := a.recordMovedCopy(toKey, in.MoveID); err != nil {
			return nil, err
		}
	}
	if err := locks.fenceMove(fromKey, in.MoveID); err != nil {
		return nil, err
	}
	if err := locks.clearMoveFence(toKey); err != nil {
		return nil, err
	}
	receipt.MoveID = in.MoveID
	receipt.From = SessionMoveEnd{ID: fromKey, SourceID: provider + ":" + from, Root: from}
	receipt.To = SessionMoveEnd{ID: toKey, SourceID: provider + ":" + to, Root: to, Path: filepath.Join(to, plan.mainTarget)}
	return receipt, nil
}

// Claude's records name no account, so a transcript a move brought in still
// holds the old account's limit records. The helper remembers when each copy
// arrived, under <support>/moved-copies, and the usage fallback skips limit
// records written before then. A re-run of the same move keeps the first time.
func (a *App) movedCopyPath(key string) string {
	digest := sha256.Sum256([]byte(key))
	return filepath.Join(a.Config.Support, "moved-copies", hex.EncodeToString(digest[:]))
}

func (a *App) recordMovedCopy(key, moveID string) error {
	path := a.movedCopyPath(key)
	if data, err := os.ReadFile(path); err == nil && strings.HasPrefix(string(data), moveID+" ") {
		return nil
	}
	err := writeAtomically(path, func(file *os.File) error {
		_, err := file.WriteString(moveID + " " + strconv.FormatInt(time.Now().Unix(), 10) + "\n")
		return err
	})
	if err != nil {
		return errors.New("Camp couldn't record the moved session")
	}
	return nil
}

// movedCopyTime is when a move last brought this session in, or 0.
func (a *App) movedCopyTime(key string) int64 {
	file, err := os.Open(a.movedCopyPath(key))
	if err != nil {
		return 0
	}
	defer file.Close()
	data, _ := io.ReadAll(io.LimitReader(file, 128))
	fields := strings.Fields(string(data))
	if len(fields) != 2 {
		return 0
	}
	at, _ := strconv.ParseInt(fields[1], 10, 64)
	return at
}

// moveFile is one logical file of the session. For a Codex rollout the plain
// .jsonl and its .jsonl.zst twin are the same file: Codex reads the plain one
// when both exist.
type moveFile struct {
	relative string // as stored in the source, .zst included
	log      bool   // append-only transcript: the prefix rule applies
	main     bool   // holds the parent's own turns (attempt marker search)
	before   os.FileInfo
}

type movePlan struct {
	provider, id, from, to string
	rerun, strip           bool
	files                  []moveFile
	children               []string
	main                   string // absolute path of the source transcript
	mainTarget             string // its copy, relative to the destination
}

func plainName(relative string) string { return strings.TrimSuffix(relative, ".zst") }

// codexFiles finds the rollout, its revert chain (rollout-…-T_<rolloutId>,
// linked by history_base) and every descendant thread's rollouts, archived
// and compressed ones included.
func (p *movePlan) codexFiles(ctx context.Context) error {
	p.children = []string{}
	if isFile(filepath.Join(p.from, "state_5.sqlite")) {
		children, err := codexDescendants(ctx, p.from, p.id)
		if err != nil {
			return err
		}
		p.children = children
	}
	wanted := map[string]bool{p.id: true}
	for _, child := range p.children {
		wanted[child] = true
	}
	found := map[string]string{} // plain relative path -> stored relative path
	for _, folder := range []string{"sessions", "archived_sessions"} {
		base := filepath.Join(p.from, folder)
		if !isDir(base) {
			continue
		}
		err := filepath.WalkDir(base, func(path string, entry fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if entry.IsDir() || !entry.Type().IsRegular() {
				return nil
			}
			thread := rolloutThread(entry.Name())
			if !wanted[thread] {
				return nil
			}
			relative, _ := filepath.Rel(p.from, path)
			plain := plainName(relative)
			if stored, ok := found[plain]; !ok || strings.HasSuffix(stored, ".zst") {
				found[plain] = relative
			}
			if len(found) > maxMoveFiles {
				return errors.New("This session has too many files to move")
			}
			return ctx.Err()
		})
		if err != nil {
			return err
		}
	}
	plains := make([]string, 0, len(found))
	for plain := range found {
		plains = append(plains, plain)
	}
	sort.Strings(plains)
	for _, plain := range plains {
		relative := found[plain]
		main := rolloutThread(filepath.Base(relative)) == p.id
		p.files = append(p.files, moveFile{relative: relative, log: true, main: main})
		if main {
			// The newest rollout of the thread is the one Codex appends to.
			p.main = filepath.Join(p.from, relative)
		}
	}
	if p.main == "" {
		return errors.New("Camp couldn't find this session's history in its profile")
	}
	if path := codexRolloutPath(ctx, p.from, p.id); path != "" {
		if relative, err := filepath.Rel(p.from, path); err == nil && found[plainName(relative)] != "" {
			p.main = filepath.Join(p.from, found[plainName(relative)])
		}
	}
	return nil
}

// rolloutThread parses Codex's rollout file name: rollout-<19-char
// timestamp>-<thread>[_<rolloutId>].jsonl[.zst].
func rolloutThread(name string) string {
	core, ok := strings.CutPrefix(strings.TrimSuffix(name, ".zst"), "rollout-")
	if !ok || !strings.HasSuffix(core, ".jsonl") {
		return ""
	}
	core = strings.TrimSuffix(core, ".jsonl")
	if len(core) < 21 || core[19] != '-' {
		return ""
	}
	thread, _, _ := strings.Cut(core[20:], "_")
	return thread
}

func codexDescendants(ctx context.Context, root, id string) ([]string, error) {
	db, err := openReadDB(filepath.Join(root, "state_5.sqlite"))
	if err != nil {
		return nil, err
	}
	defer db.Close()
	rows, err := db.QueryContext(ctx, `WITH RECURSIVE children(id) AS (SELECT child_thread_id FROM thread_spawn_edges WHERE parent_thread_id=?
UNION SELECT e.child_thread_id FROM thread_spawn_edges e JOIN children c ON e.parent_thread_id=c.id)
SELECT id FROM children WHERE id<>? LIMIT 1025`, id, id)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		// Older stores have no spawn edges: the thread has no children.
		return []string{}, nil
	}
	defer rows.Close()
	children := []string{}
	for rows.Next() {
		var child string
		if err := rows.Scan(&child); err != nil {
			return nil, err
		}
		if !validSessionID(child) || child == "." || child == ".." {
			continue
		}
		children = append(children, child)
	}
	if len(children) > 1024 {
		return nil, errors.New("This session has too many subagents to move")
	}
	sort.Strings(children)
	return children, rows.Err()
}

func codexRolloutPath(ctx context.Context, root, id string) string {
	db, err := openReadDB(filepath.Join(root, "state_5.sqlite"))
	if err != nil {
		return ""
	}
	defer db.Close()
	var path string
	if db.QueryRowContext(ctx, "SELECT rollout_path FROM threads WHERE id=?", id).Scan(&path) != nil {
		return ""
	}
	return path
}

// claudeFiles is the transcript projects/<slug>/<id>.jsonl and its <id>/
// folder: subagents, workflows, tool results and the custom title.
func (p *movePlan) claudeFiles() error {
	p.main = findTranscript(Source{Root: p.from}, p.id)
	if p.main == "" {
		return errors.New("Camp couldn't find this session's history in its profile")
	}
	relative, _ := filepath.Rel(p.from, p.main)
	p.files = append(p.files, moveFile{relative: relative, log: true, main: true})
	folder := strings.TrimSuffix(p.main, ".jsonl")
	if !isDir(folder) {
		return nil
	}
	return filepath.WalkDir(folder, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() || !entry.Type().IsRegular() {
			return nil
		}
		relative, _ := filepath.Rel(p.from, path)
		p.files = append(p.files, moveFile{relative: relative, log: strings.HasSuffix(path, ".jsonl")})
		if len(p.files) > maxMoveFiles {
			return errors.New("This session has too many files to move")
		}
		return nil
	})
}

type moveAction int

const (
	moveUnchanged moveAction = iota
	moveWrite                // copy the source file as stored
	movePlain                // write the source's content to the plain path
)

type moveStep struct {
	file   moveFile
	action moveAction
	target string // destination path, relative
	stale  string // a superseded .zst twin to remove, relative
}

// run checks every file before writing any, so a conflict leaves the
// destination as it was.
func (p *movePlan) run(ctx context.Context, attempt string) (*SessionMoveReceipt, error) {
	steps := []moveStep{}
	for index := range p.files {
		file := &p.files[index]
		source := filepath.Join(p.from, file.relative)
		info, err := os.Lstat(source)
		if err != nil || !info.Mode().IsRegular() {
			return nil, errMoveChanged
		}
		file.before = info
		if file.log && !strings.HasSuffix(source, ".zst") && info.Size() > 0 {
			if complete, err := endsWithNewline(source); err != nil || !complete {
				return nil, errMoveWriting
			}
		}
		step, err := p.compare(*file)
		if err != nil {
			return nil, err
		}
		steps = append(steps, step)
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	receipt := &SessionMoveReceipt{Provider: p.provider, SessionID: p.id, Files: []MovedFile{}, Children: p.children}
	for _, step := range steps {
		source := filepath.Join(p.from, step.file.relative)
		destination := filepath.Join(p.to, step.target)
		mode, removed := "unchanged", 0
		var err error
		switch {
		case step.action == moveUnchanged:
		case p.strip && step.file.log:
			mode = "stripped"
			removed, err = writeStripped(source, destination, p.provider)
		case step.action == movePlain:
			mode, err = "copied", writeContent(source, destination)
		default:
			mode, err = cloneOrCopy(source, destination)
		}
		if err != nil {
			return nil, err
		}
		if step.stale != "" {
			if err := os.Remove(filepath.Join(p.to, step.stale)); err != nil && !os.IsNotExist(err) {
				return nil, err
			}
		}
		receipt.StrippedItems += removed
		info, err := os.Stat(destination)
		if err != nil {
			return nil, err
		}
		receipt.Files = append(receipt.Files, MovedFile{Path: step.target, Bytes: info.Size(), Mode: mode})
		if source == p.main {
			p.mainTarget = step.target
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	for _, file := range p.files {
		after, err := os.Lstat(filepath.Join(p.from, file.relative))
		if err != nil || !os.SameFile(file.before, after) || after.Size() != file.before.Size() || !after.ModTime().Equal(file.before.ModTime()) {
			return nil, errMoveChanged
		}
	}
	if attempt != "" {
		var err error
		receipt.AttemptRecorded, receipt.AttemptHadOutput, err = p.attemptMarker(ctx, attempt)
		if err != nil {
			return nil, err
		}
	}
	if receipt.Children == nil {
		receipt.Children = []string{}
	}
	return receipt, nil
}

// compare applies the prefix rule. A transcript is copied only when the
// destination is missing or holds a byte prefix of the source. When the
// source is a prefix of the destination, the destination already continued:
// that is only accepted when re-running the same move. A Codex rollout and
// its .zst twin are one file, and Codex reads the plain one when both exist.
func (p *movePlan) compare(file moveFile) (moveStep, error) {
	source := filepath.Join(p.from, file.relative)
	plain := plainName(file.relative)
	compressed := plain + ".zst"
	current := ""
	if isFile(filepath.Join(p.to, plain)) {
		current = plain
	} else if p.provider == "Codex" && isFile(filepath.Join(p.to, compressed)) {
		current = compressed
	}
	step := moveStep{file: file, action: moveWrite, target: file.relative}
	if current == plain || p.strip && file.log {
		step.target = plain
	}
	if step.target != file.relative {
		// The source is compressed; write its content to the plain file.
		step.action = movePlain
	}
	if step.target == plain && current == compressed {
		step.stale = compressed
	}
	if current == "" {
		return step, nil
	}
	destination := filepath.Join(p.to, current)
	unchanged := moveStep{file: file, action: moveUnchanged, target: current}
	if !file.log {
		// Metadata files (custom title, subagent descriptors) follow the
		// transcript: the source copy wins.
		if same, err := sameContent(source, destination); err != nil || same {
			return unchanged, err
		}
		return step, nil
	}
	if p.strip {
		// The retry replaces the earlier copy and anything its failed resume
		// added, but never work that continued after an earlier retry.
		relation, err := compareStripped(source, destination, p.provider)
		if err != nil {
			return step, err
		}
		if relation == contentEqual || relation == contentDestinationLonger {
			return unchanged, nil
		}
		if relation == contentDiverged {
			if relation, err = compareContent(source, destination); err != nil || relation == contentDiverged {
				return step, errors.Join(errMoveConflict, err)
			}
		}
		return step, nil
	}
	relation, err := compareContent(source, destination)
	if err != nil {
		return step, err
	}
	switch relation {
	case contentEqual:
		return unchanged, nil
	case contentSourceLonger:
		return step, nil
	case contentDestinationLonger:
		if p.rerun {
			return unchanged, nil
		}
	}
	return step, errMoveConflict
}

type contentRelation int

const (
	contentEqual contentRelation = iota
	contentSourceLonger
	contentDestinationLonger
	contentDiverged
)

// openContent reads a transcript's content; .zst files are decompressed.
func openContent(path string) (io.ReadCloser, error) {
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	if !strings.HasSuffix(path, ".zst") {
		return file, nil
	}
	decoder, err := zstd.NewReader(file, zstd.WithDecoderConcurrency(1), zstd.WithDecoderMaxMemory(1<<30))
	if err != nil {
		file.Close()
		return nil, err
	}
	return &zstdContent{decoder: decoder, file: file}, nil
}

type zstdContent struct {
	decoder *zstd.Decoder
	file    *os.File
}

func (z *zstdContent) Read(p []byte) (int, error) { return z.decoder.Read(p) }
func (z *zstdContent) Close() error               { z.decoder.Close(); return z.file.Close() }

func compareContent(source, destination string) (contentRelation, error) {
	left, err := openContent(source)
	if err != nil {
		return contentDiverged, err
	}
	defer left.Close()
	return compareWith(left, destination)
}

// compareWith reports how the source content relates to the destination's.
func compareWith(left io.Reader, destination string) (contentRelation, error) {
	right, err := openContent(destination)
	if err != nil {
		return contentDiverged, err
	}
	defer right.Close()
	a, b := bufio.NewReaderSize(left, 1<<16), bufio.NewReaderSize(right, 1<<16)
	bufferA, bufferB := make([]byte, 1<<16), make([]byte, 1<<16)
	for {
		n, errA := io.ReadFull(a, bufferA)
		m, errB := io.ReadFull(b, bufferB)
		if errA != nil && errA != io.EOF && errA != io.ErrUnexpectedEOF || errB != nil && errB != io.EOF && errB != io.ErrUnexpectedEOF {
			return contentDiverged, errors.New("Camp couldn't read the session's files")
		}
		shorter := min(n, m)
		if !bytes.Equal(bufferA[:shorter], bufferB[:shorter]) {
			return contentDiverged, nil
		}
		switch {
		case n == m && n < len(bufferA):
			return contentEqual, nil
		case n > m:
			return contentSourceLonger, nil
		case m > n:
			return contentDestinationLonger, nil
		}
	}
}

func sameContent(source, destination string) (bool, error) {
	relation, err := compareContent(source, destination)
	return relation == contentEqual, err
}

func endsWithNewline(path string) (bool, error) {
	file, err := os.Open(path)
	if err != nil {
		return false, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return false, err
	}
	last := make([]byte, 1)
	if _, err := file.ReadAt(last, info.Size()-1); err != nil {
		return false, err
	}
	return last[0] == '\n', nil
}

// writeAtomically fills a private temporary file beside the destination and
// renames it into place.
func writeAtomically(destination string, fill func(*os.File) error) error {
	if err := os.MkdirAll(filepath.Dir(destination), 0700); err != nil {
		return err
	}
	file, err := os.CreateTemp(filepath.Dir(destination), ".camp-move-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if err = file.Chmod(0600); err == nil {
		err = fill(file)
	}
	if err == nil {
		err = file.Sync()
	}
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(file.Name(), destination)
	}
	if err == nil {
		err = syncDirectory(filepath.Dir(destination))
	}
	return err
}

func syncDirectory(path string) error {
	directory, err := os.Open(path)
	if err != nil {
		return err
	}
	defer directory.Close()
	return directory.Sync()
}

// cloneOrCopy uses an APFS clone when it can (no extra space, instant), and
// a copied temporary file otherwise. Both end with a rename.
func cloneOrCopy(source, destination string) (string, error) {
	if err := os.MkdirAll(filepath.Dir(destination), 0700); err != nil {
		return "", err
	}
	temporary := filepath.Join(filepath.Dir(destination), ".camp-move-clone-"+filepath.Base(destination))
	_ = os.Remove(temporary)
	if cloneFile(source, temporary) == nil {
		err := os.Chmod(temporary, 0600)
		if err == nil {
			err = os.Rename(temporary, destination)
		}
		if err == nil {
			err = syncDirectory(filepath.Dir(destination))
		}
		if err != nil {
			_ = os.Remove(temporary)
			return "", err
		}
		return "cloned", nil
	}
	return "copied", writeContentRaw(source, destination)
}

func writeContentRaw(source, destination string) error {
	input, err := os.OpenFile(source, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer input.Close()
	return writeAtomically(destination, func(file *os.File) error { _, err := io.Copy(file, input); return err })
}

// writeContent writes a transcript's decompressed content.
func writeContent(source, destination string) error {
	input, err := openContent(source)
	if err != nil {
		return err
	}
	defer input.Close()
	return writeAtomically(destination, func(file *os.File) error { _, err := io.Copy(file, input); return err })
}

// attemptMarker reports whether Camp's attempt id reached the moved
// transcript, and whether the provider produced anything after it.
func (p *movePlan) attemptMarker(ctx context.Context, attempt string) (bool, bool, error) {
	recorded, output := false, false
	for _, file := range p.files {
		if !file.main {
			continue
		}
		input, err := openContent(filepath.Join(p.from, file.relative))
		if err != nil {
			return false, false, err
		}
		err = eachLine(ctx, input, func(line []byte) error {
			if !recorded {
				recorded = bytes.Contains(line, []byte(attempt)) && markerLine(p.provider, line, attempt)
				return nil
			}
			output = output || outputLine(p.provider, line)
			return nil
		})
		input.Close()
		if err != nil {
			return false, false, err
		}
	}
	return recorded, output, nil
}

func eachLine(ctx context.Context, input io.Reader, visit func([]byte) error) error {
	reader := bufio.NewReaderSize(input, 1<<16)
	for {
		line, err := reader.ReadBytes('\n')
		if len(bytes.TrimSpace(line)) > 0 {
			if visitErr := visit(line); visitErr != nil {
				return visitErr
			}
		}
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
	}
}

func decodeLine(line []byte) map[string]any {
	var value map[string]any
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.UseNumber()
	if decoder.Decode(&value) != nil {
		return nil
	}
	return value
}

// Codex stores clientUserMessageId as payload.item.client_id of the user
// message's item_completed event; Claude stores the stream-json uuid as the
// record uuid.
func markerLine(provider string, line []byte, attempt string) bool {
	value := decodeLine(line)
	if provider == "Codex" {
		payload := object(value["payload"])
		return str(value["type"]) == "event_msg" && str(payload["type"]) == "item_completed" && str(object(payload["item"])["client_id"]) == attempt
	}
	return str(value["type"]) == "user" && str(value["uuid"]) == attempt
}

// outputLine is model output or tool work. User and developer messages,
// reasoning, compaction and Claude's own synthetic error records are not.
func outputLine(provider string, line []byte) bool {
	value := decodeLine(line)
	if provider == "Codex" {
		payload := object(value["payload"])
		if str(value["type"]) == "event_msg" {
			return str(payload["type"]) == "agent_message"
		}
		if str(value["type"]) != "response_item" {
			return false
		}
		switch str(payload["type"]) {
		case "message":
			return str(payload["role"]) == "assistant"
		case "reasoning", "compaction", "compaction_summary", "compacted", "ghost_snapshot", "":
			return false
		}
		return true
	}
	if str(value["type"]) != "assistant" || value["isApiErrorMessage"] == true || value["isSidechain"] == true || str(object(value["message"])["model"]) == "<synthetic>" {
		return false
	}
	for _, block := range array(object(value["message"])["content"]) {
		item := object(block)
		if str(item["type"]) == "tool_use" || str(item["type"]) == "text" && strings.TrimSpace(str(item["text"])) != "" {
			return true
		}
	}
	return false
}
