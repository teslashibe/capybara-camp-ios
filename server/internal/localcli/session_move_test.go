package localcli

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/klauspost/compress/zstd"
)

// Thread ids follow Codex's UUID v7 shape; none of them exist anywhere real.
const (
	moveThread     = "01a175b4-7ee9-7c12-a722-e8cc8b890d78"
	moveChild      = "01a175b4-c331-7b11-9d5e-1f2e3d4c5b6a"
	moveGrandchild = "01a175b4-c332-7b11-9d5e-1f2e3d4c5b6b"
	moveUnrelated  = "01a175b4-dddd-7b11-9d5e-1f2e3d4c5b6c"
	moveAttempt    = "2c9e6f1a-5b7d-4a3e-9c1f-0d8e7b6a5c4d"
	moveRollout    = "sessions/2026/10/25/rollout-2026-10-25T10-00-00-" + moveThread + ".jsonl"
	moveReverted   = "sessions/2026/10/26/rollout-2026-10-26T09-00-00-" + moveThread + "_01a175b9-0000-7000-8000-000000000001.jsonl"
	moveChildFile  = "sessions/2026/10/25/rollout-2026-10-25T10-05-00-" + moveChild + ".jsonl.zst"
	moveGrandFile  = "archived_sessions/rollout-2026-10-25T10-06-00-" + moveGrandchild + ".jsonl"
)

func jsonLines(values ...map[string]any) string {
	var buffer bytes.Buffer
	for _, value := range values {
		data, _ := json.Marshal(value)
		buffer.Write(data)
		buffer.WriteByte('\n')
	}
	return buffer.String()
}

func codexLine(kind string, payload map[string]any) map[string]any {
	return map[string]any{"timestamp": "2026-10-25T17:00:00.000Z", "type": kind, "payload": payload}
}

// codexMoveRollout is a rollout shaped like codex 0.163's: earlier turns with
// encrypted reasoning, a compaction item, then the attempt that hit a limit.
func codexMoveRollout(marker string, output bool) string {
	lines := []map[string]any{
		codexLine("session_meta", map[string]any{"id": moveThread, "cwd": "/work"}),
		codexLine("response_item", map[string]any{"type": "message", "role": "user", "content": []any{map[string]any{"type": "input_text", "text": "Remember KUMQUAT"}}}),
		codexLine("response_item", map[string]any{"type": "reasoning", "summary": []any{}, "content": nil, "encrypted_content": "gAAAA-account-a-blob"}),
		codexLine("response_item", map[string]any{"type": "message", "role": "assistant", "content": []any{map[string]any{"type": "output_text", "text": "Noted"}}}),
		codexLine("response_item", map[string]any{"type": "compaction", "encrypted_content": "gAAAA-compaction"}),
		codexLine("response_item", map[string]any{"type": "message", "role": "user", "content": []any{map[string]any{"type": "input_text", "text": "Write the notes"}}}),
	}
	if marker != "" {
		lines = append(lines, codexLine("event_msg", map[string]any{"type": "item_completed", "item": map[string]any{"type": "UserMessage", "client_id": marker, "content": []any{}}}))
	}
	if output {
		lines = append(lines, codexLine("response_item", map[string]any{"type": "reasoning", "encrypted_content": "gAAAA-second"}),
			codexLine("response_item", map[string]any{"type": "function_call", "name": "exec_command", "arguments": "{}", "call_id": "call_1"}),
			codexLine("response_item", map[string]any{"type": "function_call_output", "call_id": "call_1", "output": "ok"}))
	}
	lines = append(lines, codexLine("event_msg", map[string]any{"type": "task_complete", "error": map[string]any{"codex_error_info": "usage_limit_exceeded"}}))
	return jsonLines(lines...)
}

func compress(t *testing.T, text string) string {
	t.Helper()
	encoder, err := zstd.NewWriter(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer encoder.Close()
	return string(encoder.EncodeAll([]byte(text), nil))
}

type moveFixture struct {
	a        *App
	from, to string
}

// newMoveFixture makes two throwaway Codex homes. Process inspection reports
// no Codex process, so ownership checks pass without touching the Mac.
func newMoveFixture(t *testing.T, provider string) *moveFixture {
	t.Helper()
	a := fixture(t)
	a.systemCapture = func(context.Context, string, []string, time.Duration, int) (int, []byte, error) { return 0, nil, nil }
	f := &moveFixture{a: a}
	if provider == "Codex" {
		f.from, f.to = filepath.Join(a.Config.Home, ".codex"), filepath.Join(a.Config.Home, ".codex-pipeline")
		for _, root := range []string{f.from, f.to} {
			if err := os.MkdirAll(filepath.Join(root, "sessions"), 0700); err != nil {
				t.Fatal(err)
			}
		}
	} else {
		f.from, f.to = filepath.Join(a.Config.Home, ".claude"), filepath.Join(a.Config.Home, ".claude-work")
		for _, root := range []string{f.from, f.to} {
			if err := os.MkdirAll(filepath.Join(root, "projects"), 0700); err != nil {
				t.Fatal(err)
			}
		}
	}
	// Receipts name canonical roots (the temporary folder is under /private).
	f.from, _ = filepath.EvalSymlinks(f.from)
	f.to, _ = filepath.EvalSymlinks(f.to)
	return f
}

func (f *moveFixture) move(t *testing.T, moveID, from, to, provider, session string, options map[string]any) (SessionMoveReceipt, error) {
	t.Helper()
	request := map[string]any{"moveID": moveID, "attemptID": moveAttempt, "from": map[string]any{"provider": provider, "root": from, "sessionID": session}, "to": map[string]any{"root": to}}
	for key, value := range options {
		request[key] = value
	}
	data, _ := json.Marshal(request)
	value, err := f.a.Run(t.Context(), "session-move", bytes.NewReader(data))
	if err != nil {
		return SessionMoveReceipt{}, err
	}
	encoded, _ := json.Marshal(value)
	var receipt SessionMoveReceipt
	if err := json.Unmarshal(encoded, &receipt); err != nil {
		t.Fatal(err)
	}
	return receipt, nil
}

func (f *moveFixture) codexSession(t *testing.T, rollout string) {
	t.Helper()
	write(t, filepath.Join(f.from, moveRollout), rollout)
	write(t, filepath.Join(f.from, moveReverted), jsonLines(codexLine("session_meta", map[string]any{"id": moveThread, "history_base": map[string]any{"thread_id": moveThread, "end_ordinal_exclusive": 3, "end_byte_offset": 200}})))
	write(t, filepath.Join(f.from, moveChildFile), compress(t, jsonLines(codexLine("session_meta", map[string]any{"id": moveChild}),
		codexLine("response_item", map[string]any{"type": "reasoning", "encrypted_content": "gAAAA-child"}),
		codexLine("response_item", map[string]any{"type": "message", "role": "assistant", "content": []any{map[string]any{"type": "output_text", "text": "Child done"}}}))))
	write(t, filepath.Join(f.from, moveGrandFile), jsonLines(codexLine("session_meta", map[string]any{"id": moveGrandchild})))
	write(t, filepath.Join(f.from, "sessions/2026/10/25/rollout-2026-10-25T11-00-00-"+moveUnrelated+".jsonl"), jsonLines(codexLine("session_meta", map[string]any{"id": moveUnrelated})))
	db := makeDB(t, filepath.Join(f.from, "state_5.sqlite"), `CREATE TABLE threads(id,title,cwd,updated_at,rollout_path,source); CREATE TABLE thread_spawn_edges(parent_thread_id,child_thread_id);`)
	if _, err := db.Exec(`INSERT INTO threads VALUES(?,'Notes','/work',1,?,'cli')`, moveThread, filepath.Join(f.from, moveReverted)); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO thread_spawn_edges VALUES(?,?),(?,?)`, moveThread, moveChild, moveChild, moveGrandchild); err != nil {
		t.Fatal(err)
	}
	db.Close()
}

func lockContent(t *testing.T, a *App, key string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(a.Config.Support, "run-"+hexDigest(key)+".lock"))
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return string(data)
}

func hexDigest(key string) string {
	sum := sha256.Sum256([]byte(key))
	return hex.EncodeToString(sum[:])
}

func readText(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestSessionMoveCopiesACodexThreadWithItsLineageAndChildren(t *testing.T) {
	f := newMoveFixture(t, "Codex")
	f.codexSession(t, codexMoveRollout(moveAttempt, false))
	moveID := uuid.NewString()
	receipt, err := f.move(t, moveID, f.from, f.to, "Codex", moveThread, nil)
	if err != nil {
		t.Fatal(err)
	}
	paths := []string{}
	for _, file := range receipt.Files {
		paths = append(paths, file.Path)
		if file.Mode != "cloned" && file.Mode != "copied" || file.Bytes == 0 {
			t.Fatal("Unexpected file mode", file)
		}
		if readText(t, filepath.Join(f.to, file.Path)) != readText(t, filepath.Join(f.from, file.Path)) {
			t.Fatal("The copy differs from the source", file.Path)
		}
		if info, _ := os.Stat(filepath.Join(f.to, file.Path)); info.Mode().Perm() != 0600 {
			t.Fatal("A moved file is not private", file.Path, info.Mode())
		}
	}
	slices.Sort(paths)
	want := []string{moveGrandFile, moveChildFile, moveRollout, moveReverted}
	slices.Sort(want)
	if !slices.Equal(paths, want) {
		t.Fatal("Wrong file set", paths)
	}
	if !slices.Equal(receipt.Children, []string{moveChild, moveGrandchild}) || receipt.SessionID != moveThread || receipt.MoveID != moveID {
		t.Fatalf("%+v", receipt)
	}
	if receipt.To.ID != "Codex:"+f.to+":"+moveThread || receipt.To.SourceID != "Codex:"+f.to || receipt.To.Path != filepath.Join(f.to, moveReverted) || receipt.From.ID != "Codex:"+f.from+":"+moveThread {
		t.Fatalf("%+v", receipt)
	}
	if !receipt.AttemptRecorded || receipt.AttemptHadOutput {
		t.Fatal("The marker was recorded with no output after it", receipt)
	}
	// The stale copy is fenced; the destination is not.
	fromKey, toKey := "Codex:"+f.from+":"+moveThread, "Codex:"+f.to+":"+moveThread
	if lockContent(t, f.a, fromKey) != moveFencePrefix+moveID+"\n" || lockContent(t, f.a, toKey) != "" {
		t.Fatal("Wrong fences", lockContent(t, f.a, fromKey), lockContent(t, f.a, toKey))
	}
	locks, _ := f.a.sessionLocks()
	if err := locks.acquire(fromKey); !errors.Is(err, errSessionMoved) {
		t.Fatal("The moved-away copy can still run", err)
	}
	if err := locks.acquireForHandoff(fromKey, uuid.NewString()); !errors.Is(err, errSessionMoved) {
		t.Fatal("The moved-away copy can still be transferred", err)
	}
	if err := locks.acquire(toKey); err != nil {
		t.Fatal(err)
	}
	locks.close()
	if fences, err := f.a.transferFences(t.Context()); err != nil || len(fences) != 0 {
		t.Fatal("A move is not a transfer to recover", fences, err)
	}
	// Codex's writer locks were released and removed in both homes.
	for _, root := range []string{f.from, f.to} {
		entries, _ := os.ReadDir(filepath.Join(root, "thread-writer-locks"))
		for _, entry := range entries {
			if entry.Name() != ".coordination.lock" {
				t.Fatal("A writer lock was left behind", root, entry.Name())
			}
		}
	}
	if _, err := os.Stat(filepath.Join(f.to, "sessions/2026/10/25/rollout-2026-10-25T11-00-00-"+moveUnrelated+".jsonl")); !os.IsNotExist(err) {
		t.Fatal("An unrelated thread was copied")
	}

	// Re-running the same move changes nothing.
	again, err := f.move(t, moveID, f.from, f.to, "Codex", moveThread, nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, file := range again.Files {
		if file.Mode != "unchanged" {
			t.Fatal("A re-run rewrote a file", file)
		}
	}
	// The destination continued; a re-run of the same move still succeeds,
	// and a new move of the fenced copy is refused.
	appendText(t, filepath.Join(f.to, moveReverted), jsonLines(codexLine("event_msg", map[string]any{"type": "agent_message", "message": "Continued on B"})))
	if again, err = f.move(t, moveID, f.from, f.to, "Codex", moveThread, nil); err != nil {
		t.Fatal(err)
	}
	if _, err = f.move(t, uuid.NewString(), f.from, f.to, "Codex", moveThread, nil); !errors.Is(err, errSessionMoved) {
		t.Fatal("A fenced copy moved again", err)
	}

	// Moving back: the old copy is a byte prefix of the newer one, so it is
	// extended, unfenced, and the other side is fenced instead.
	back := uuid.NewString()
	receipt, err = f.move(t, back, f.to, f.from, "Codex", moveThread, nil)
	if err != nil {
		t.Fatal(err)
	}
	if readText(t, filepath.Join(f.from, moveReverted)) != readText(t, filepath.Join(f.to, moveReverted)) {
		t.Fatal("Moving back did not bring the new work")
	}
	modes := map[string]string{}
	for _, file := range receipt.Files {
		modes[file.Path] = file.Mode
	}
	if modes[moveReverted] == "unchanged" || modes[moveRollout] != "unchanged" {
		t.Fatal(modes)
	}
	if lockContent(t, f.a, fromKey) != "" || lockContent(t, f.a, toKey) != moveFencePrefix+back+"\n" {
		t.Fatal("Moving back did not swap the fences")
	}
}

func appendText(t *testing.T, path, text string) {
	t.Helper()
	file, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if _, err := file.WriteString(text); err != nil {
		t.Fatal(err)
	}
}

func TestSessionMoveCopiesOnlyOverABytePrefix(t *testing.T) {
	f := newMoveFixture(t, "Codex")
	rollout := codexMoveRollout(moveAttempt, true)
	f.codexSession(t, rollout)
	// The destination holds an older copy of the rollout: it is extended.
	lines := strings.SplitAfter(rollout, "\n")
	write(t, filepath.Join(f.to, moveRollout), strings.Join(lines[:3], ""))
	receipt, err := f.move(t, uuid.NewString(), f.from, f.to, "Codex", moveThread, nil)
	if err != nil {
		t.Fatal(err)
	}
	if readText(t, filepath.Join(f.to, moveRollout)) != rollout || !receipt.AttemptRecorded || !receipt.AttemptHadOutput {
		t.Fatal("The prefix copy was not extended", receipt)
	}

	// A destination that diverged is a conflict, and nothing is written.
	g := newMoveFixture(t, "Codex")
	g.codexSession(t, rollout)
	write(t, filepath.Join(g.to, moveRollout), strings.Join(lines[:2], "")+`{"type":"event_msg","payload":{"type":"agent_message","message":"Other work"}}`+"\n")
	if _, err := g.move(t, uuid.NewString(), g.from, g.to, "Codex", moveThread, nil); !errors.Is(err, errMoveConflict) {
		t.Fatal("A diverged copy was overwritten", err)
	}
	if _, err := os.Stat(filepath.Join(g.to, moveReverted)); !os.IsNotExist(err) {
		t.Fatal("A conflict still wrote other files")
	}
	if lockContent(t, g.a, "Codex:"+g.from+":"+moveThread) != "" {
		t.Fatal("A failed move fenced the source")
	}
	// A compressed destination copy counts by its content.
	h := newMoveFixture(t, "Codex")
	h.codexSession(t, rollout)
	write(t, filepath.Join(h.to, moveRollout+".zst"), compress(t, strings.Join(lines[:4], "")))
	if _, err := h.move(t, uuid.NewString(), h.from, h.to, "Codex", moveThread, nil); err != nil {
		t.Fatal(err)
	}
	if readText(t, filepath.Join(h.to, moveRollout)) != rollout || isFile(filepath.Join(h.to, moveRollout+".zst")) {
		t.Fatal("The compressed prefix was not superseded by the plain rollout")
	}
	// An incomplete last line means Codex is still writing.
	i := newMoveFixture(t, "Codex")
	i.codexSession(t, rollout+`{"type":"event_msg"`)
	if _, err := i.move(t, uuid.NewString(), i.from, i.to, "Codex", moveThread, nil); !errors.Is(err, errMoveWriting) {
		t.Fatal(err)
	}
}

func TestSessionMoveReportsTheAttemptMarker(t *testing.T) {
	for _, c := range []struct {
		marker           string
		output           bool
		recorded, before bool
	}{{"", false, false, false}, {moveAttempt, false, true, false}, {moveAttempt, true, true, true}, {uuid.NewString(), true, false, false}} {
		f := newMoveFixture(t, "Codex")
		f.codexSession(t, codexMoveRollout(c.marker, c.output))
		receipt, err := f.move(t, uuid.NewString(), f.from, f.to, "Codex", moveThread, nil)
		if err != nil {
			t.Fatal(err)
		}
		if receipt.AttemptRecorded != c.recorded || receipt.AttemptHadOutput != c.before {
			t.Fatal(c, receipt.AttemptRecorded, receipt.AttemptHadOutput)
		}
	}
}

func TestSessionMoveWaitsForAnActiveCodexWriter(t *testing.T) {
	f := newMoveFixture(t, "Codex")
	f.codexSession(t, codexMoveRollout(moveAttempt, false))
	// A Codex process writing the child holds its writer lock.
	directory := filepath.Join(f.from, "thread-writer-locks")
	if err := os.MkdirAll(directory, 0700); err != nil {
		t.Fatal(err)
	}
	held, err := os.OpenFile(filepath.Join(directory, moveChild+".lock"), os.O_RDWR|os.O_CREATE, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	if err := syscall.Flock(int(held.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	if _, err := f.move(t, uuid.NewString(), f.from, f.to, "Codex", moveThread, nil); !errors.Is(err, errCodexWriterBusy) {
		t.Fatal(err)
	}
	if isFile(filepath.Join(f.to, moveRollout)) || isFile(filepath.Join(directory, moveThread+".lock")) {
		t.Fatal("A busy writer still let the move copy files or keep its locks")
	}
	_ = syscall.Flock(int(held.Fd()), syscall.LOCK_UN)
	moveID := uuid.NewString()
	if _, err := f.move(t, moveID, f.from, f.to, "Codex", moveThread, nil); err != nil {
		t.Fatal(err)
	}
	// Camp's recovery re-runs the move after a crash. The source is fenced by
	// then, so Codex opening the old copy doesn't stop it; another move does.
	if err := syscall.Flock(int(held.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	if receipt, err := f.move(t, moveID, f.from, f.to, "Codex", moveThread, nil); err != nil || !receipt.AttemptRecorded || receipt.Files[0].Mode != "unchanged" {
		t.Fatal("The re-run of a fenced move stopped at the old copy's writer", err, receipt)
	}
	if _, err := f.move(t, uuid.NewString(), f.from, f.to, "Codex", moveThread, nil); !errors.Is(err, errSessionMoved) {
		t.Fatal("A new move took the fenced copy", err)
	}
}

func TestSessionMoveStripsEncryptedReasoningForTheRetry(t *testing.T) {
	f := newMoveFixture(t, "Codex")
	f.codexSession(t, codexMoveRollout(moveAttempt, true))
	moveID := uuid.NewString()
	if _, err := f.move(t, uuid.NewString(), f.from, f.to, "Codex", moveThread, map[string]any{"stripEncrypted": true}); err == nil {
		t.Fatal("A strip ran before the move")
	}
	if _, err := f.move(t, moveID, f.from, f.to, "Codex", moveThread, nil); err != nil {
		t.Fatal(err)
	}
	// The new account refused the copy: its failed resume appended a turn.
	appendText(t, filepath.Join(f.to, moveRollout), jsonLines(codexLine("event_msg", map[string]any{"type": "task_complete", "error": map[string]any{"message": "invalid encrypted content"}})))
	receipt, err := f.move(t, moveID, f.from, f.to, "Codex", moveThread, map[string]any{"stripEncrypted": true})
	if err != nil {
		t.Fatal(err)
	}
	stripped := readText(t, filepath.Join(f.to, moveRollout))
	if receipt.StrippedItems != 3 || strings.Contains(stripped, `"reasoning"`) || strings.Contains(stripped, "invalid encrypted content") || !strings.Contains(stripped, "gAAAA-compaction") ||
		!strings.Contains(stripped, "KUMQUAT") || !strings.Contains(stripped, "function_call_output") || !strings.Contains(stripped, moveAttempt) {
		t.Fatal("Wrong stripped copy", receipt.StrippedItems, stripped)
	}
	modes := map[string]string{}
	for _, file := range receipt.Files {
		modes[file.Path] = file.Mode
	}
	// A compressed child is rewritten as plain JSONL; files with nothing to
	// strip stay as they were.
	if modes[moveRollout] != "stripped" || modes[plainName(moveChildFile)] != "stripped" || isFile(filepath.Join(f.to, moveChildFile)) || modes[moveReverted] != "unchanged" {
		t.Fatal(modes)
	}
	again, err := f.move(t, moveID, f.from, f.to, "Codex", moveThread, map[string]any{"stripEncrypted": true})
	if err != nil {
		t.Fatal(err)
	}
	for _, file := range again.Files {
		if file.Mode != "unchanged" {
			t.Fatal("A repeated strip changed the copy", again.Files)
		}
	}
	if !receipt.AttemptRecorded || !receipt.AttemptHadOutput {
		t.Fatal(receipt)
	}
}

func TestSessionMoveCopiesAClaudeSessionAndItsFolder(t *testing.T) {
	f := newMoveFixture(t, "Claude")
	session := "6f0c5e1a-2b3c-4d5e-8f9a-0b1c2d3e4f5a"
	project := filepath.Join("projects", "-Users-person-work")
	record := func(kind, id, parent string, content []any, extra map[string]any) map[string]any {
		value := map[string]any{"type": kind, "uuid": id, "parentUuid": parent, "sessionId": session, "isSidechain": false, "message": map[string]any{"role": kind, "model": "claude-opus-5-5", "content": content}}
		for key, item := range extra {
			value[key] = item
		}
		return value
	}
	transcript := jsonLines(
		record("user", "u1", "", []any{map[string]any{"type": "text", "text": "Remember KUMQUAT <tag>"}}, nil),
		record("assistant", "a1", "u1", []any{map[string]any{"type": "thinking", "thinking": "", "signature": "sig-account-a"}}, nil),
		record("assistant", "a2", "a1", []any{map[string]any{"type": "text", "text": "Noted <b> & kept"}}, nil),
		record("user", moveAttempt, "a2", []any{map[string]any{"type": "text", "text": "Write the notes"}}, nil),
		record("assistant", "a3", moveAttempt, []any{map[string]any{"type": "text", "text": "You've hit your weekly limit · resets Oct 24 at 11pm (America/Los_Angeles)"}}, map[string]any{"isApiErrorMessage": true, "error": "rate_limit"}),
	)
	write(t, filepath.Join(f.from, project, session+".jsonl"), transcript)
	write(t, filepath.Join(f.from, project, session, "subagents", "agent-1.jsonl"), jsonLines(record("assistant", "s1", "", []any{map[string]any{"type": "redacted_thinking", "data": "blob"}, map[string]any{"type": "text", "text": "Sub"}}, map[string]any{"isSidechain": true})))
	write(t, filepath.Join(f.from, project, session, "subagents", "agent-1.meta.json"), `{"agentType":"general"}`)
	write(t, filepath.Join(f.from, project, session, "custom-title.json"), `{"title":"Notes"}`)
	write(t, filepath.Join(f.from, project, "other-session.jsonl"), jsonLines(record("user", "x", "", nil, nil)))
	// The destination already has an older title: metadata follows the
	// transcript being moved.
	write(t, filepath.Join(f.to, project, session, "custom-title.json"), `{"title":"Old"}`)
	moveID := uuid.NewString()
	receipt, err := f.move(t, moveID, f.from, f.to, "Claude", session, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(receipt.Files) != 4 || receipt.To.Path != filepath.Join(f.to, project, session+".jsonl") || len(receipt.Children) != 0 {
		t.Fatalf("%+v", receipt)
	}
	for _, path := range []string{session + ".jsonl", filepath.Join(session, "subagents", "agent-1.jsonl"), filepath.Join(session, "subagents", "agent-1.meta.json"), filepath.Join(session, "custom-title.json")} {
		if readText(t, filepath.Join(f.to, project, path)) != readText(t, filepath.Join(f.from, project, path)) {
			t.Fatal("Not copied", path)
		}
	}
	if isFile(filepath.Join(f.to, project, "other-session.jsonl")) {
		t.Fatal("Another session was copied")
	}
	// The marker is there; the synthetic limit text is not output.
	if !receipt.AttemptRecorded || receipt.AttemptHadOutput {
		t.Fatal(receipt)
	}
	if lockContent(t, f.a, "Claude:"+f.from+":"+session) != moveFencePrefix+moveID+"\n" {
		t.Fatal("The Claude source was not fenced")
	}

	// The retry drops thinking blocks and relinks the chain around a record
	// left empty.
	receipt, err = f.move(t, moveID, f.from, f.to, "Claude", session, map[string]any{"stripEncrypted": true})
	if err != nil {
		t.Fatal(err)
	}
	if receipt.StrippedItems != 2 {
		t.Fatal(receipt.StrippedItems)
	}
	records := []map[string]any{}
	for _, line := range strings.Split(strings.TrimSpace(readText(t, filepath.Join(f.to, project, session+".jsonl"))), "\n") {
		records = append(records, decodeLine([]byte(line)))
	}
	if len(records) != 4 || records[1]["uuid"] != "a2" || records[1]["parentUuid"] != "u1" || !strings.Contains(readText(t, filepath.Join(f.to, project, session+".jsonl")), "Noted <b> & kept") {
		t.Fatal("Wrong stripped Claude transcript", records)
	}
	sub := readText(t, filepath.Join(f.to, project, session, "subagents", "agent-1.jsonl"))
	if strings.Contains(sub, "redacted_thinking") || !strings.Contains(sub, `"Sub"`) {
		t.Fatal(sub)
	}
}

func TestSessionMoveValidatesProfilesAndIdentity(t *testing.T) {
	f := newMoveFixture(t, "Codex")
	f.codexSession(t, codexMoveRollout(moveAttempt, false))
	provider := filepath.Join(f.a.Config.Home, ".codex-venice")
	if err := os.MkdirAll(filepath.Join(provider, "sessions"), 0700); err != nil {
		t.Fatal(err)
	}
	record, _ := newProviderRecord("openrouter", "", "", nil)
	data, _ := json.Marshal(record)
	write(t, filepath.Join(provider, providerRecordFile), string(data))
	for name, c := range map[string]struct {
		moveID, from, to, provider, session string
	}{
		"bad move id":      {"move", f.from, f.to, "Codex", moveThread},
		"same profile":     {uuid.NewString(), f.from, f.from, "Codex", moveThread},
		"unknown profile":  {uuid.NewString(), f.from, filepath.Join(f.a.Config.Home, "elsewhere"), "Codex", moveThread},
		"provider profile": {uuid.NewString(), f.from, provider, "Codex", moveThread},
		"other provider":   {uuid.NewString(), f.from, f.to, "Claude", moveThread},
		"bad session":      {uuid.NewString(), f.from, f.to, "Codex", "../" + moveThread},
		"missing session":  {uuid.NewString(), f.from, f.to, "Codex", moveUnrelated + "0"},
	} {
		if _, err := f.move(t, c.moveID, c.from, c.to, c.provider, c.session, nil); err == nil {
			t.Fatal("Accepted", name)
		}
	}
	// A source held for a cloud transfer never moves.
	locks, _ := f.a.sessionLocks()
	key := "Codex:" + f.from + ":" + moveThread
	if err := locks.acquire(key); err != nil {
		t.Fatal(err)
	}
	if err := locks.fence(key, uuid.NewString()); err != nil {
		t.Fatal(err)
	}
	locks.close()
	if _, err := f.move(t, uuid.NewString(), f.from, f.to, "Codex", moveThread, nil); err == nil || !strings.Contains(err.Error(), "cloud transfer") {
		t.Fatal(err)
	}
	if _, err := f.move(t, uuid.NewString(), f.from, f.to, "Codex", moveThread, map[string]any{"unknown": true}); err == nil {
		t.Fatal("Accepted an unknown field")
	}
}

func TestRolloutThreadParsesCodexFileNames(t *testing.T) {
	for name, want := range map[string]string{
		"rollout-2026-10-25T10-00-00-" + moveThread + ".jsonl":                                          moveThread,
		"rollout-2026-10-25T10-00-00-" + moveThread + ".jsonl.zst":                                      moveThread,
		"rollout-2026-10-26T09-00-00-" + moveThread + "_01a175b9-0000-7000-8000-000000000001.jsonl":     moveThread,
		"rollout-2026-10-26T09-00-00-" + moveThread + "_01a175b9-0000-7000-8000-000000000001.jsonl.zst": moveThread,
		"rollout-2026-10-25T10-00-00-" + moveThread + ".json":                                           "",
		"session-2026-10-25T10-00-00-" + moveThread + ".jsonl":                                          "",
		".camp-move-clone-rollout-2026-10-25T10-00-00-" + moveThread + ".jsonl":                         "",
	} {
		if got := rolloutThread(name); got != want {
			t.Fatal(name, got)
		}
	}
}
