package localcli

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"math/rand"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/teslashibe/capybara-camp/server/internal/config"
)

const feedThreads = `PRAGMA journal_mode=WAL;
CREATE TABLE threads(id TEXT PRIMARY KEY, title, cwd, updated_at, updated_at_ms, rollout_path, source, creator_account_id, archived, model)`

// codexWriter is a held-open writer connection, as Codex keeps one.
func codexWriter(t *testing.T, root string) *sql.DB {
	t.Helper()
	db := makeDB(t, filepath.Join(root, "state_5.sqlite"), feedThreads)
	db.SetMaxOpenConns(1)
	return db
}

func insertThread(t *testing.T, db *sql.DB, id, title string, ms int64, source string) {
	t.Helper()
	if _, err := db.Exec("INSERT OR REPLACE INTO threads VALUES(?,?,?,?,?,?,?,?,?,?)", id, title, "/tmp", ms/1000, ms, "", source, "account", 0, "model"); err != nil {
		t.Fatal(err)
	}
}

func claudeLine(id, text, model string) string {
	data, _ := json.Marshal(map[string]any{"type": "user", "sessionId": id, "cwd": "/tmp", "message": map[string]any{"content": text, "model": model}})
	return string(data) + "\n"
}

func appendFile(t *testing.T, path, text string) {
	t.Helper()
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if _, err := f.WriteString(text); err != nil {
		t.Fatal(err)
	}
}

func writeDesktopTitle(t *testing.T, home, name, id, title string, at float64) string {
	t.Helper()
	data, _ := json.Marshal(map[string]any{"cliSessionId": id, "lastActivityAt": at, "title": title, "model": "desktop-model"})
	path := filepath.Join(desktopTitlesDir(home), "a", "b", name)
	write(t, path, string(data))
	return path
}

// feedState is the app's view: the snapshot, then every diff applied.
type feedState struct {
	sessions map[string]Session
	status   feedStatus
}

func (s *feedState) apply(t *testing.T, upserts []Session, removed []string, status *feedStatus) {
	t.Helper()
	for _, value := range upserts {
		s.sessions[value.ID] = value
	}
	for _, id := range removed {
		if _, ok := s.sessions[id]; !ok {
			t.Fatalf("removed an id that was never sent: %s", id)
		}
		delete(s.sessions, id)
	}
	if status != nil {
		s.status = *status
	}
}

func startFeed(t *testing.T, a *App) (*sessionFeed, *feedState) {
	t.Helper()
	f, err := a.loadFeed(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(f.close)
	state := &feedState{sessions: map[string]Session{}, status: f.status()}
	f.last = &state.status
	for _, value := range f.snapshot() {
		state.sessions[value.ID] = value
	}
	return f, state
}

func step(t *testing.T, f *sessionFeed, state *feedState, input feedInput) ([]Session, []string) {
	t.Helper()
	touched, err := f.apply(context.Background(), input)
	if err != nil {
		t.Fatal(err)
	}
	upserts, removed := f.diff(touched)
	state.apply(t, upserts, removed, f.changedStatus())
	return upserts, removed
}

// requireScan checks the feed's state against a fresh Scan with its own
// empty cache, field by field.
func requireScan(t *testing.T, a *App, state *feedState) {
	t.Helper()
	fresh := *a
	fresh.Config.Support = t.TempDir()
	result, err := fresh.Scan(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]Session{}
	for _, value := range result.Sessions {
		want[value.ID] = value
	}
	if len(want) != len(state.sessions) {
		t.Fatalf("feed has %d sessions, Scan has %d\nfeed %v\nscan %v", len(state.sessions), len(want), keys(state.sessions), keys(want))
	}
	for id, value := range want {
		if got, ok := state.sessions[id]; !ok || !sameSession(got, value) {
			t.Fatalf("session %s differs\nfeed %+v\nscan %+v", id, got, value)
		}
	}
	if !reflect.DeepEqual(result.Sources, state.status.Sources) || !reflect.DeepEqual(result.Errors, state.status.Errors) || !reflect.DeepEqual(result.FailedRoots, state.status.FailedRoots) {
		t.Fatalf("status differs\nfeed %+v\nscan %+v %v %v", state.status, result.Sources, result.Errors, result.FailedRoots)
	}
}

func keys(values map[string]Session) []string {
	result := []string{}
	for key := range values {
		result = append(result, key)
	}
	sort.Strings(result)
	return result
}

func canonicalRoot(t *testing.T, path string) string {
	t.Helper()
	if err := os.MkdirAll(path, 0700); err != nil {
		t.Fatal(err)
	}
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		t.Fatal(err)
	}
	return resolved
}

// feedFixture uses resolved paths, as FSEvents reports them to the app.
func feedFixture(t *testing.T) *App {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return New(config.Local{Home: filepath.Join(root, "home"), UsersDir: filepath.Join(root, "users"), Support: filepath.Join(root, "support")})
}

func TestSessionFeedSnapshotMatchesScan(t *testing.T) {
	a := feedFixture(t)
	codex := canonicalRoot(t, filepath.Join(a.Config.Home, ".codex"))
	db := codexWriter(t, codex)
	insertThread(t, db, "one", strings.Repeat("long title ", 400), 1_793_000_000_123, "cli")
	insertThread(t, db, "child", "Child", 1_793_000_000_456, `{"subagent":{}}`)
	legacy := canonicalRoot(t, filepath.Join(a.Config.Home, ".codex-legacy"))
	write(t, filepath.Join(legacy, "sessions", "2026", "a.jsonl"), `{"payload":{"id":"old","cwd":"/tmp"}}`+"\n")
	write(t, filepath.Join(legacy, "archived_sessions", "b.jsonl"), `{"payload":{"id":"older","cwd":"/tmp"}}`+"\n")
	claude := canonicalRoot(t, filepath.Join(a.Config.Home, ".claude"))
	write(t, filepath.Join(claude, "projects", "p", "first.jsonl"), claudeLine("same", "First file", "m1"))
	write(t, filepath.Join(claude, "projects", "q", "second.jsonl"), claudeLine("same", "Second file", "m2"))
	write(t, filepath.Join(claude, "projects", "p", "agent-x.jsonl"), claudeLine("agent", "Agent", ""))
	write(t, filepath.Join(claude, "projects", "p", "side.jsonl"), `{"type":"user","isSidechain":true,"message":{"content":"child"}}`+"\n")
	write(t, filepath.Join(claude, "projects", "p", "titled.jsonl"), claudeLine("titled", "Transcript title", ""))
	writeDesktopTitle(t, a.Config.Home, "local_1.json", "titled", "Desktop title", 5)
	writeDesktopTitle(t, a.Config.Home, "local_2.json", "titled", "Older desktop title", 4)
	_, state := startFeed(t, a)
	requireScan(t, a, state)
	if got := state.sessions["Claude:"+claude+":titled"]; got.Title != "Desktop title" || got.Model != "desktop-model" {
		t.Fatal("desktop title rule differs", got)
	}
	if got := state.sessions["Codex:"+codex+":one"]; len([]rune(got.Title)) != 110 {
		t.Fatal("Codex title was not bounded", got.Title)
	}
	if _, ok := state.sessions["Codex:"+codex+":child"]; ok {
		t.Fatal("subagent became a card")
	}
}

func TestSessionFeedCodexFindsLateAndOldRows(t *testing.T) {
	a := feedFixture(t)
	root := canonicalRoot(t, filepath.Join(a.Config.Home, ".codex"))
	db := codexWriter(t, root)
	insertThread(t, db, "newest", "Newest", 1_793_000_100_000, "cli")
	f, state := startFeed(t, a)
	id := "Codex:" + root
	queries := f.byID[id].codex.queries

	// No commit since the last read: one pragma, no row queries, no frame content.
	if upserts, removed := step(t, f, state, feedInput{Codex: []string{id}}); len(upserts)+len(removed) != 0 || f.byID[id].codex.queries != queries {
		t.Fatal("an unchanged data_version ran queries", upserts, removed)
	}
	// A row stamped well below the newest row still arrives.
	insertThread(t, db, "late", strings.Repeat("x", 3000), 1_793_000_000_000, "cli")
	insertThread(t, db, "sub", "Subagent", 1_793_000_200_000, `{"subagent":{"parent":"newest"}}`)
	upserts, _ := step(t, f, state, feedInput{Codex: []string{id}})
	if len(upserts) != 1 || upserts[0].SessionID != "late" || len([]rune(upserts[0].Title)) != 110 {
		t.Fatal("late row was not delivered once", upserts)
	}
	// Two rows in the same millisecond across two commits are each sent once.
	insertThread(t, db, "same-a", "Same A", 1_793_000_300_000, "cli")
	upserts, _ = step(t, f, state, feedInput{Codex: []string{id}})
	insertThread(t, db, "same-b", "Same B", 1_793_000_300_000, "cli")
	second, _ := step(t, f, state, feedInput{Codex: []string{id}})
	if len(upserts) != 1 || upserts[0].SessionID != "same-a" || len(second) != 1 || second[0].SessionID != "same-b" {
		t.Fatal("equal timestamps were not each delivered once", upserts, second)
	}
	// Archive without a timestamp change, and a deleted row.
	if _, err := db.Exec("UPDATE threads SET archived=1 WHERE id='late'"); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec("DELETE FROM threads WHERE id='same-a'"); err != nil {
		t.Fatal(err)
	}
	upserts, removed := step(t, f, state, feedInput{Codex: []string{id}})
	if len(upserts) != 1 || !upserts[0].Archived || len(removed) != 1 || removed[0] != id+":same-a" {
		t.Fatal("archive or delete was missed", upserts, removed)
	}
	// A changed row whose card looks the same sends nothing.
	if _, err := db.Exec("UPDATE threads SET updated_at_ms=updated_at_ms+1 WHERE id='newest'"); err != nil {
		t.Fatal(err)
	}
	if upserts, removed := step(t, f, state, feedInput{Codex: []string{id}}); len(upserts)+len(removed) != 0 {
		t.Fatal("an invisible change produced a frame", upserts, removed)
	}
	requireScan(t, a, state)
}

func TestSessionFeedReconnectsReplacedDatabase(t *testing.T) {
	a := feedFixture(t)
	root := canonicalRoot(t, filepath.Join(a.Config.Home, ".codex"))
	db := codexWriter(t, root)
	insertThread(t, db, "before", "Before", 1_793_000_000_000, "cli")
	f, state := startFeed(t, a)
	id := "Codex:" + root
	_ = db.Close()
	// The replacement is a new inode; the open connection still reads the old one.
	next := filepath.Join(root, "state_5.sqlite.next")
	replacement := makeDB(t, next, strings.TrimPrefix(feedThreads, "PRAGMA journal_mode=WAL;\n"))
	insertThread(t, replacement, "after", "After", 1_793_000_000_001, "cli")
	_ = replacement.Close()
	for _, suffix := range []string{"-wal", "-shm"} {
		_ = os.Remove(filepath.Join(root, "state_5.sqlite"+suffix))
	}
	if err := os.Rename(next, filepath.Join(root, "state_5.sqlite")); err != nil {
		t.Fatal(err)
	}
	upserts, removed := step(t, f, state, feedInput{Codex: []string{id}})
	if len(upserts) != 1 || upserts[0].SessionID != "after" || len(removed) != 1 || removed[0] != id+":before" {
		t.Fatal("replaced database was not reopened", upserts, removed)
	}
	// A database that disappears sends the profile through discovery again.
	if err := os.Remove(filepath.Join(root, "state_5.sqlite")); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(root, "sessions"), 0700); err != nil {
		t.Fatal(err)
	}
	step(t, f, state, feedInput{Codex: []string{id}})
	requireScan(t, a, state)
}

func TestSessionFeedClaudeFilesAndTitles(t *testing.T) {
	a := feedFixture(t)
	root := canonicalRoot(t, filepath.Join(a.Config.Home, ".claude"))
	project := filepath.Join(root, "projects", "p")
	write(t, filepath.Join(project, "keep.jsonl"), claudeLine("keep", "Keep", "m"))
	f, state := startFeed(t, a)
	id := "Claude:" + root

	path := filepath.Join(project, "new.jsonl")
	write(t, path, claudeLine("new", "Brand new", "m1"))
	upserts, _ := step(t, f, state, feedInput{Paths: []string{path}})
	if len(upserts) != 1 || upserts[0].Title != "Brand new" || state.status.Sources[0].Count != 2 {
		t.Fatal("new transcript missing", upserts, state.status)
	}
	time.Sleep(5 * time.Millisecond)
	appendFile(t, path, `{"type":"assistant","message":{"model":"m2","content":"reply"}}`+"\n")
	upserts, _ = step(t, f, state, feedInput{Paths: []string{path}})
	if len(upserts) != 1 || upserts[0].Model != "m2" {
		t.Fatal("append with a new model missing", upserts)
	}
	for _, name := range []string{"agent-ignored.jsonl", "side.jsonl"} {
		write(t, filepath.Join(project, name), `{"type":"user","isSidechain":true,"sessionId":"x","message":{"content":"child"}}`+"\n")
		if upserts, removed := step(t, f, state, feedInput{Paths: []string{filepath.Join(project, name)}}); len(upserts)+len(removed) != 0 {
			t.Fatal("agent or sidechain file became a card", name)
		}
	}
	nested := filepath.Join(project, "keep", "subagents", "agent-a.jsonl")
	write(t, nested, claudeLine("nested", "Nested", ""))
	if upserts, removed := step(t, f, state, feedInput{Paths: []string{nested}}); len(upserts)+len(removed) != 0 {
		t.Fatal("subagent transcript became a card")
	}
	// Desktop titles rename a card; the newest lastActivityAt wins.
	meta := writeDesktopTitle(t, a.Config.Home, "local_1.json", "keep", "Desktop name", 10)
	upserts, _ = step(t, f, state, feedInput{Paths: []string{meta}})
	if len(upserts) != 1 || upserts[0].Title != "Desktop name" {
		t.Fatal("desktop title did not rename", upserts)
	}
	older := writeDesktopTitle(t, a.Config.Home, "local_0.json", "keep", "Older name", 9)
	if upserts, _ := step(t, f, state, feedInput{Paths: []string{older}}); len(upserts) != 0 {
		t.Fatal("an older desktop record renamed the card", upserts)
	}
	if err := os.Remove(meta); err != nil {
		t.Fatal(err)
	}
	upserts, _ = step(t, f, state, feedInput{Paths: []string{meta}})
	if len(upserts) != 1 || upserts[0].Title != "Older name" {
		t.Fatal("deleting the newest desktop record did not fall back", upserts)
	}
	// Like Scan, a changed sessions-index.json does not re-title a cached card.
	write(t, filepath.Join(project, "sessions-index.json"), `{"entries":[{"sessionId":"new","summary":"Index title"}]}`)
	if upserts, _ := step(t, f, state, feedInput{Paths: []string{filepath.Join(project, "sessions-index.json")}}); len(upserts) != 0 {
		t.Fatal("index change re-titled", upserts)
	}
	if err := f.saveCache(); err != nil {
		t.Fatal(err)
	}
	scan, err := a.Scan(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, value := range scan.Sessions {
		if value.SessionID == "new" && value.Title != state.sessions[id+":new"].Title {
			t.Fatal("Scan and feed disagree after an index change")
		}
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	_, removed := step(t, f, state, feedInput{Paths: []string{path}})
	if len(removed) != 1 || removed[0] != id+":new" {
		t.Fatal("deleted transcript was not removed", removed)
	}
	// A project folder moved away removes its cards; moved back, they return.
	moved := filepath.Join(a.Config.Home, "moved-project")
	if err := os.Rename(project, moved); err != nil {
		t.Fatal(err)
	}
	_, removed = step(t, f, state, feedInput{Paths: []string{project}})
	if len(removed) != 1 {
		t.Fatal("folder move did not remove its sessions", removed)
	}
	if err := os.Rename(moved, project); err != nil {
		t.Fatal(err)
	}
	upserts, _ = step(t, f, state, feedInput{Paths: []string{project}})
	if len(upserts) != 1 {
		t.Fatal("folder move back did not restore its sessions", upserts)
	}
	requireScan(t, a, state)
}

func TestSessionFeedDuplicateClaudeIDs(t *testing.T) {
	a := feedFixture(t)
	root := canonicalRoot(t, filepath.Join(a.Config.Home, ".claude"))
	older := filepath.Join(root, "projects", "a", "older.jsonl")
	newer := filepath.Join(root, "projects", "b", "newer.jsonl")
	write(t, older, claudeLine("dup", "Older file", "old"))
	past := time.Now().Add(-time.Hour)
	if err := os.Chtimes(older, past, past); err != nil {
		t.Fatal(err)
	}
	write(t, newer, claudeLine("dup", "Newer file", "new"))
	f, state := startFeed(t, a)
	id := "Claude:" + root + ":dup"
	if state.sessions[id].Path != newer {
		t.Fatal("snapshot did not keep the newer file")
	}
	// An append to the older file makes it the newest, as Scan would.
	appendFile(t, older, `{"type":"assistant","message":{"model":"old2","content":"x"}}`+"\n")
	step(t, f, state, feedInput{Paths: []string{older}})
	if state.sessions[id].Path != older {
		t.Fatal("append to the older duplicate did not win", state.sessions[id])
	}
	requireScan(t, a, state)
	// Deleting the winning file falls back to the other one.
	if err := os.Remove(older); err != nil {
		t.Fatal(err)
	}
	step(t, f, state, feedInput{Paths: []string{older}})
	if state.sessions[id].Path != newer {
		t.Fatal("delete did not fall back to the remaining duplicate", state.sessions[id])
	}
	requireScan(t, a, state)
	if err := os.Remove(newer); err != nil {
		t.Fatal(err)
	}
	if _, removed := step(t, f, state, feedInput{Paths: []string{newer}}); len(removed) != 1 {
		t.Fatal("last duplicate delete did not remove the card")
	}
}

func TestSessionFeedRescanAndDiscovery(t *testing.T) {
	a := feedFixture(t)
	claude := canonicalRoot(t, filepath.Join(a.Config.Home, ".claude"))
	write(t, filepath.Join(claude, "projects", "p", "one.jsonl"), claudeLine("one", "One", ""))
	codex := canonicalRoot(t, filepath.Join(a.Config.Home, ".codex"))
	db := codexWriter(t, codex)
	insertThread(t, db, "row", "Row", 1_793_000_000_000, "cli")
	f, state := startFeed(t, a)
	// Silent edits, as after dropped events or sleep, appear on a rescan.
	write(t, filepath.Join(claude, "projects", "p", "two.jsonl"), claudeLine("two", "Two", ""))
	if err := os.Remove(filepath.Join(claude, "projects", "p", "one.jsonl")); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec("UPDATE threads SET archived=1"); err != nil {
		t.Fatal(err)
	}
	upserts, removed := step(t, f, state, feedInput{Rescan: []string{"Claude:" + claude, "Codex:" + codex}})
	if len(upserts) != 2 || len(removed) != 1 {
		t.Fatal("rescan missed silent edits", upserts, removed)
	}
	// A new profile folder appears on discovery; a removed one takes its cards.
	extra := canonicalRoot(t, filepath.Join(a.Config.Home, ".claude-work"))
	write(t, filepath.Join(extra, "projects", "w", "w.jsonl"), claudeLine("w", "Work", ""))
	upserts, _ = step(t, f, state, feedInput{Discover: true})
	if len(upserts) != 1 || len(state.status.Sources) != 3 {
		t.Fatal("new profile not discovered", upserts, state.status)
	}
	if err := os.RemoveAll(extra); err != nil {
		t.Fatal(err)
	}
	_, removed = step(t, f, state, feedInput{Discover: true})
	if len(removed) != 1 || len(state.status.Sources) != 2 {
		t.Fatal("removed profile kept its cards", removed, state.status)
	}
	requireScan(t, a, state)
}

// pipeFeed runs the action over pipes, as camp-local does.
type pipeFeed struct {
	input  *io.PipeWriter
	output *bufio.Scanner
	done   chan error
}

func runPipeFeed(t *testing.T, a *App) *pipeFeed {
	t.Helper()
	inRead, inWrite := io.Pipe()
	outRead, outWrite := io.Pipe()
	p := &pipeFeed{input: inWrite, output: bufio.NewScanner(outRead), done: make(chan error, 1)}
	p.output.Buffer(make([]byte, 64<<10), 4<<20)
	go func() {
		err := a.SessionFeed(context.Background(), inRead, outWrite)
		_ = inRead.CloseWithError(io.ErrClosedPipe)
		_ = outWrite.CloseWithError(io.EOF)
		p.done <- err
	}()
	t.Cleanup(func() { _ = inWrite.Close(); _ = outRead.Close() })
	return p
}

func (p *pipeFeed) next(t *testing.T) ([]feedFrame, []Session, []string) {
	t.Helper()
	var frames []feedFrame
	var upserts []Session
	var removed []string
	for p.output.Scan() {
		var frame feedFrame
		if err := json.Unmarshal(p.output.Bytes(), &frame); err != nil {
			t.Fatal(err)
		}
		frames = append(frames, frame)
		for _, raw := range frame.Upserts {
			var s Session
			if err := json.Unmarshal(raw, &s); err != nil {
				t.Fatal(err)
			}
			upserts = append(upserts, s)
		}
		removed = append(removed, frame.Removed...)
		if !frame.More {
			return frames, upserts, removed
		}
	}
	t.Fatal("feed output ended", p.output.Err())
	return nil, nil, nil
}

func (p *pipeFeed) send(t *testing.T, line string) {
	t.Helper()
	if _, err := p.input.Write([]byte(line + "\n")); err != nil {
		t.Fatal(err)
	}
}

func TestSessionFeedProtocol(t *testing.T) {
	previous := feedFrameBudget
	feedFrameBudget = 2048
	t.Cleanup(func() { feedFrameBudget = previous })
	a := feedFixture(t)
	root := canonicalRoot(t, filepath.Join(a.Config.Home, ".claude"))
	for i := range 40 {
		write(t, filepath.Join(root, "projects", "p", fmt.Sprintf("s%02d.jsonl", i)), claudeLine(fmt.Sprintf("s%02d", i), "Session", ""))
	}
	p := runPipeFeed(t, a)
	frames, upserts, _ := p.next(t)
	if len(frames) < 3 || frames[0].Type != "snapshot" || len(upserts) != 40 || frames[len(frames)-1].Status == nil || frames[0].Status != nil {
		t.Fatal("snapshot did not split under the frame budget", len(frames), len(upserts))
	}
	for _, frame := range frames {
		data, _ := json.Marshal(frame)
		if len(data) > 4096 {
			t.Fatal("frame exceeded its budget", len(data))
		}
	}
	// Foreign paths are ignored and still answered, so the app's slot frees.
	p.send(t, `{"type":"changed","seq":1,"paths":["/etc/passwd","relative/path","`+root+`/projects/p/../../../x.jsonl"]}`)
	frames, upserts, removed := p.next(t)
	if len(frames) != 1 || frames[0].Seq != 1 || frames[0].Type != "diff" || len(upserts)+len(removed) != 0 || frames[0].Status != nil {
		t.Fatal("foreign paths changed state", frames)
	}
	paths, _ := json.Marshal(make([]string, feedPathLimit+1))
	p.send(t, `{"type":"changed","seq":2,"paths":`+string(paths)+`}`)
	if err := <-p.done; err == nil || !strings.Contains(err.Error(), "too many") {
		t.Fatal("oversized path list accepted", err)
	}
	q := runPipeFeed(t, a)
	q.next(t)
	// The feed stops reading at the limit, so this write fails part way.
	_, _ = q.input.Write([]byte(`{"type":"changed","seq":1,"paths":["` + strings.Repeat("x", feedInputLimit) + `"]}` + "\n"))
	if err := <-q.done; err == nil {
		t.Fatal("oversized input line accepted")
	}
	r := runPipeFeed(t, a)
	r.next(t)
	_ = r.input.Close()
	if err := <-r.done; err != nil {
		t.Fatal("input EOF is a clean stop", err)
	}
}

// TestSessionFeedReplayMatchesScan applies random edits to every kind of
// profile, sends only the paths and profiles an app would report, and checks
// the feed against a fresh Scan after each batch.
func TestSessionFeedReplayMatchesScan(t *testing.T) {
	for seed := range int64(5) {
		t.Run(fmt.Sprint(seed), func(t *testing.T) { replayFeed(t, seed) })
	}
}

func replayFeed(t *testing.T, seed int64) {
	a := feedFixture(t)
	claude := canonicalRoot(t, filepath.Join(a.Config.Home, ".claude"))
	codex := canonicalRoot(t, filepath.Join(a.Config.Home, ".codex"))
	legacy := canonicalRoot(t, filepath.Join(a.Config.Home, ".codex-legacy"))
	db := codexWriter(t, codex)
	if err := os.MkdirAll(filepath.Join(legacy, "sessions"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(claude, "projects"), 0700); err != nil {
		t.Fatal(err)
	}
	insertThread(t, db, "seed", "Seed", 1_793_000_000_000, "cli")
	f, state := startFeed(t, a)
	rng := rand.New(rand.NewSource(seed))
	clock := time.Now().Add(-48 * time.Hour)
	var claudeFiles, legacyFiles []string
	for round := range 30 {
		input := feedInput{}
		for range 1 + rng.Intn(5) {
			clock = clock.Add(time.Duration(1+rng.Intn(3000)) * time.Millisecond)
			switch rng.Intn(9) {
			case 0, 1:
				path := filepath.Join(claude, "projects", fmt.Sprintf("p%d", rng.Intn(3)), fmt.Sprintf("f%d.jsonl", rng.Intn(12)))
				write(t, path, claudeLine(fmt.Sprintf("c%d", rng.Intn(6)), fmt.Sprintf("Claude %d", round), fmt.Sprintf("m%d", rng.Intn(3))))
				_ = os.Chtimes(path, clock, clock)
				claudeFiles = append(claudeFiles, path)
				input.Paths = append(input.Paths, path)
			case 2:
				if len(claudeFiles) > 0 {
					path := claudeFiles[rng.Intn(len(claudeFiles))]
					if _, err := os.Stat(path); err == nil {
						appendFile(t, path, `{"type":"assistant","message":{"model":"m9","content":"x"}}`+"\n")
						_ = os.Chtimes(path, clock, clock)
					}
					input.Paths = append(input.Paths, path)
				}
			case 3:
				if len(claudeFiles) > 0 {
					path := claudeFiles[rng.Intn(len(claudeFiles))]
					_ = os.Remove(path)
					input.Paths = append(input.Paths, path)
				}
			case 4:
				path := writeDesktopTitle(t, a.Config.Home, fmt.Sprintf("local_%d.json", rng.Intn(4)), fmt.Sprintf("c%d", rng.Intn(6)), fmt.Sprintf("Desk %d", round), float64(rng.Intn(5)))
				input.Paths = append(input.Paths, path)
			case 5:
				ms := clock.UnixMilli() - int64(rng.Intn(3))*86_400_000
				source := "cli"
				if rng.Intn(4) == 0 {
					source = `{"subagent":{}}`
				}
				insertThread(t, db, fmt.Sprintf("t%d", rng.Intn(10)), fmt.Sprintf("Thread %d", round), ms, source)
				input.Codex = append(input.Codex, "Codex:"+codex)
			case 6:
				if _, err := db.Exec("UPDATE threads SET archived=1-archived WHERE id=?", fmt.Sprintf("t%d", rng.Intn(10))); err != nil {
					t.Fatal(err)
				}
				if _, err := db.Exec("DELETE FROM threads WHERE id=?", fmt.Sprintf("t%d", rng.Intn(10))); err != nil {
					t.Fatal(err)
				}
				input.Codex = append(input.Codex, "Codex:"+codex)
			case 7:
				path := filepath.Join(legacy, "sessions", fmt.Sprintf("%d", rng.Intn(2)), fmt.Sprintf("r%d.jsonl", rng.Intn(5)))
				write(t, path, fmt.Sprintf(`{"payload":{"id":"l%d","cwd":"/tmp","title":"Legacy %d"}}`, rng.Intn(4), round)+"\n")
				_ = os.Chtimes(path, clock, clock)
				legacyFiles = append(legacyFiles, path)
				input.Paths = append(input.Paths, path)
			case 8:
				if len(legacyFiles) > 0 {
					path := legacyFiles[rng.Intn(len(legacyFiles))]
					target := filepath.Join(legacy, "archived_sessions", filepath.Base(path))
					_ = os.MkdirAll(filepath.Dir(target), 0700)
					if os.Rename(path, target) == nil {
						legacyFiles = append(legacyFiles, target)
					}
					input.Paths = append(input.Paths, path, target)
				}
			}
		}
		step(t, f, state, input)
		requireScan(t, a, state)
	}
}

// Codex and Claude Code append to their transcripts. A rollout that gains a
// settings event changes the card's tier without its row changing, both
// readers continue from the last whole line, and a rewrite is read in full.
func TestSessionFeedFollowsAppendedSettings(t *testing.T) {
	a := feedFixture(t)
	codex := canonicalRoot(t, filepath.Join(a.Config.Home, ".codex"))
	claude := canonicalRoot(t, filepath.Join(a.Config.Home, ".claude"))
	db := codexWriter(t, codex)
	rollout := filepath.Join(codex, "sessions", "one.jsonl")
	write(t, rollout, codexSettings("sol", "xhigh", "default")+"\n"+codexTurnContext("sol", "xhigh")+"\n")
	if _, err := db.Exec("INSERT INTO threads VALUES(?,?,?,?,?,?,?,?,?,?)", "one", "One", "/tmp", 1_793_000_000, 1_793_000_000_000, rollout, "cli", "account", 0, "sol"); err != nil {
		t.Fatal(err)
	}
	transcript := filepath.Join(claude, "projects", "p", "c.jsonl")
	write(t, transcript, claudeLine("c", "Hello", "")+claudeReply(`"effort":"high",`)+"\n")
	unsettled := filepath.Join(claude, "projects", "p", "u.jsonl")
	write(t, unsettled, claudeReply("")+"\n")
	f, state := startFeed(t, a)
	codexID, claudeID, unsettledID := "Codex:"+codex+":one", "Claude:"+claude+":c", "Claude:"+claude+":u"
	if state.sessions[codexID].Speed != "standard" || state.sessions[claudeID].Effort != "high" || state.sessions[unsettledID].Title != "Untitled session" {
		t.Fatal("wrong first read", state.sessions)
	}
	size := func(path string) int64 {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		return info.Size()
	}

	appendFile(t, rollout, codexOutput+"\n"+codexSettings("sol", "xhigh", "fast")+"\n")
	upserts, _ := step(t, f, state, feedInput{Paths: []string{rollout}})
	if len(upserts) != 1 || upserts[0].Speed != "fast" || f.cache.tiers.seen[rollout].Read.End != size(rollout) {
		t.Fatal("a tier written to the rollout was missed", upserts, f.cache.tiers.seen[rollout])
	}
	appendFile(t, rollout, codexOutput+"\n")
	if upserts, _ := step(t, f, state, feedInput{Paths: []string{rollout}}); len(upserts) != 0 || f.cache.tiers.seen[rollout].Read.End != size(rollout) {
		t.Fatal("lines without settings changed the tier", upserts)
	}

	appendFile(t, transcript, claudeMarker("ultra_effort_enter", false)+"\n"+claudeReply(`"perTurnEffort":"xhigh",`)+"\n")
	upserts, _ = step(t, f, state, feedInput{Paths: []string{transcript}})
	if len(upserts) != 1 || upserts[0].Effort != "xhigh" || !upserts[0].Ultracode || f.cache.claude[transcript].Read.End != size(transcript) {
		t.Fatal("appended Claude settings were missed", upserts, f.cache.claude[transcript].Read)
	}
	// A newer reply without an effort keeps the earlier effort and Ultracode.
	appendFile(t, transcript, claudeReply("")+"\n")
	step(t, f, state, feedInput{Paths: []string{transcript}})
	if s := state.sessions[claudeID]; s.Effort != "xhigh" || !s.Ultracode || s.Title != "Hello" {
		t.Fatal("a reply without settings changed the card", s)
	}
	// A head that was not settled is read again in full.
	appendFile(t, unsettled, claudeLine("u", "Later prompt", ""))
	step(t, f, state, feedInput{Paths: []string{unsettled}})
	if state.sessions[unsettledID].Title != "Later prompt" {
		t.Fatal("an unsettled head was not read again", state.sessions[unsettledID])
	}
	requireScan(t, a, state)

	// A rewrite in place, even a longer one, is not an append.
	write(t, transcript, claudeLine("c", "Rewritten "+strings.Repeat("x", int(size(transcript))), "")+claudeReply(`"effort":"low",`)+"\n")
	step(t, f, state, feedInput{Paths: []string{transcript}})
	if s := state.sessions[claudeID]; s.Effort != "low" || s.Ultracode || !strings.HasPrefix(s.Title, "Rewritten") {
		t.Fatal("a rewritten transcript kept its old reads", s)
	}
	write(t, rollout, codexSettings("sol", "xhigh", "priority")+"\n"+strings.Repeat(codexOutput+"\n", 4))
	step(t, f, state, feedInput{Paths: []string{rollout}})
	if state.sessions[codexID].Speed != observedSpeed("priority") {
		t.Fatal("a rewritten rollout kept its old tier", state.sessions[codexID])
	}
	requireScan(t, a, state)
}
