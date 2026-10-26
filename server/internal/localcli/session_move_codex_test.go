package localcli

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/teslashibe/capybara-camp/server/internal/config"
)

// limitingProvider answers like fakeProvider, with three additions taken from
// build/failover-research: a prompt containing LIMIT_NOW gets the 429 a
// ChatGPT plan returns at its usage limit, with the x-codex rate headers; a
// prompt containing THINK gets an encrypted reasoning item before the reply;
// and with refuse set, any request that replays reasoning is rejected the way
// another account rejects encrypted content it cannot verify.
type limitingProvider struct {
	*httptest.Server
	fake    *fakeProvider
	resets  int64
	mu      sync.Mutex
	prompts []map[string]any
	refuse  bool
}

func newLimitingProvider(t *testing.T) *limitingProvider {
	t.Helper()
	p := &limitingProvider{fake: &fakeProvider{models: fakeModels}, resets: time.Now().Add(2 * time.Hour).Unix()}
	p.Server = httptest.NewServer(http.HandlerFunc(p.serve))
	t.Cleanup(p.Close)
	return p
}

func (p *limitingProvider) serve(w http.ResponseWriter, r *http.Request) {
	data, _ := io.ReadAll(r.Body)
	r.Body = io.NopCloser(bytes.NewReader(data))
	var body map[string]any
	_ = json.Unmarshal(data, &body)
	if !strings.HasSuffix(r.URL.Path, "/responses") {
		p.fake.serve(w, r)
		return
	}
	p.mu.Lock()
	p.prompts = append(p.prompts, body)
	refuse := p.refuse
	p.mu.Unlock()
	input, prompt, replays := array(body["input"]), "", false
	for _, item := range input {
		message := object(item)
		if str(message["role"]) == "user" {
			prompt = textBlocks(message["content"])
		}
		replays = replays || str(message["type"]) == "reasoning"
	}
	switch {
	case refuse && replays:
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusBadRequest)
		_, _ = io.WriteString(w, jsonValue(map[string]any{"error": map[string]any{"type": "invalid_request_error", "code": "invalid_encrypted_content", "message": "The encrypted content could not be verified."}}))
	case strings.Contains(prompt, "LIMIT_NOW"):
		for key, value := range map[string]string{"x-codex-primary-used-percent": "100.0", "x-codex-primary-window-minutes": "300", "x-codex-primary-reset-at": fmt.Sprint(p.resets),
			"x-codex-secondary-used-percent": "62.0", "x-codex-secondary-window-minutes": "10080", "x-codex-secondary-reset-at": fmt.Sprint(p.resets + 3*86400), "x-codex-rate-limit-reached-type": "rate_limit_reached"} {
			w.Header().Set(key, value)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusTooManyRequests)
		_, _ = io.WriteString(w, jsonValue(map[string]any{"error": map[string]any{"type": "usage_limit_reached", "message": "The usage limit has been reached", "plan_type": "plus", "resets_at": p.resets}}))
	case strings.Contains(prompt, "THINK"):
		id := fmt.Sprintf("resp_think_%d", len(p.requests()))
		reasoning := map[string]any{"type": "reasoning", "id": "rs_" + id, "summary": []any{map[string]any{"type": "summary_text", "text": "Thinking"}}, "encrypted_content": "gAAAA-account-a-" + id}
		events := []map[string]any{{"type": "response.created", "response": map[string]any{"id": id, "object": "response", "status": "in_progress"}},
			{"type": "response.output_item.added", "output_index": 0, "item": map[string]any{"type": "reasoning", "id": "rs_" + id, "summary": []any{}}},
			{"type": "response.output_item.done", "output_index": 0, "item": reasoning}}
		events = append(events, fakeMessage(id, "CAMP_OK")...)
		events = append(events, map[string]any{"type": "response.completed", "response": map[string]any{"id": id, "object": "response", "status": "completed",
			"usage": map[string]any{"input_tokens": 10, "input_tokens_details": map[string]any{"cached_tokens": 0}, "output_tokens": 5, "output_tokens_details": map[string]any{"reasoning_tokens": 3}, "total_tokens": 15}}})
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		for _, event := range events {
			_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", event["type"], jsonValue(event))
			w.(http.Flusher).Flush()
		}
	default:
		p.fake.serve(w, r)
	}
}

func (p *limitingProvider) requests() []map[string]any {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]map[string]any{}, p.prompts...)
}

// codexMoveLab is two throwaway Codex homes that reach the fake provider
// through their own config.toml, so no real account or credential is used.
type codexMoveLab struct {
	a                 *App
	from, to, project string
	provider          *limitingProvider
	ctx               context.Context
}

func newCodexMoveLab(t *testing.T) *codexMoveLab {
	t.Helper()
	if testing.Short() {
		t.Skip("drives the installed Codex CLI")
	}
	if _, err := exec.LookPath("codex"); err != nil {
		t.Skip("codex is not installed")
	}
	if out, err := exec.Command("codex", "--version").Output(); err == nil {
		t.Log(strings.TrimSpace(string(out)))
	}
	base, _ := filepath.EvalSymlinks(t.TempDir())
	home := filepath.Join(base, "home")
	lab := &codexMoveLab{project: filepath.Join(home, "project"), provider: newLimitingProvider(t), from: filepath.Join(home, ".codex"), to: filepath.Join(home, ".codex-pipeline")}
	settings := "model_provider = \"mock\"\nmodel = \"fake/coder-1\"\n\n[model_providers.mock]\nname = \"Mock\"\nbase_url = \"" + lab.provider.URL + "/v1\"\nenv_key = \"CAMP_MOCK_KEY\"\nwire_api = \"responses\"\n"
	for _, root := range []string{lab.from, lab.to} {
		if err := os.MkdirAll(filepath.Join(root, "sessions"), 0700); err != nil {
			t.Fatal(err)
		}
		write(t, filepath.Join(root, "config.toml"), settings)
	}
	if err := os.MkdirAll(lab.project, 0700); err != nil {
		t.Fatal(err)
	}
	lab.a = New(config.Local{Home: home, UsersDir: filepath.Join(base, "users"), Support: filepath.Join(base, "support"),
		Environment: []string{"PATH=" + os.Getenv("PATH"), "HOME=" + home, "LANG=en_US.UTF-8", "CAMP_MOCK_KEY=mock-key-123456"}})
	// Ownership checks would list every Codex process on this Mac; these
	// throwaway homes have none.
	lab.a.systemCapture = func(context.Context, string, []string, time.Duration, int) (int, []byte, error) { return 0, nil, nil }
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	t.Cleanup(cancel)
	lab.ctx = ctx
	return lab
}

func (lab *codexMoveLab) run(t *testing.T, root, thread, prompt, attempt string) []map[string]any {
	t.Helper()
	events, emit := turnOutput()
	session := Session{Provider: "Codex", Root: root, CWD: lab.project, SessionID: thread}
	if err := lab.a.runConversation(lab.ctx, conversationRequest{Session: session, Prompt: prompt, AttemptID: attempt, NewSession: thread == ""}, nil, emit); err != nil {
		t.Fatal(prompt, err, *events)
	}
	return *events
}

func (lab *codexMoveLab) thread(t *testing.T, prompt string) string {
	t.Helper()
	events := lab.run(t, lab.from, "", prompt, "")
	for _, event := range events {
		if event["type"] == "session" && str(events[len(events)-1]["type"]) == "done" {
			return str(event["sessionID"])
		}
	}
	t.Fatal("The first turn failed", events)
	return ""
}

func (lab *codexMoveLab) move(t *testing.T, moveID, thread, attempt string, strip bool) *SessionMoveReceipt {
	t.Helper()
	request, _ := json.Marshal(map[string]any{"moveID": moveID, "attemptID": attempt, "from": map[string]any{"provider": "Codex", "root": lab.from, "sessionID": thread}, "to": map[string]any{"root": lab.to}, "stripEncrypted": strip})
	value, err := lab.a.Run(lab.ctx, "session-move", bytes.NewReader(request))
	if err != nil {
		t.Fatal(err)
	}
	return value.(*SessionMoveReceipt)
}

// The contract test for session moves with the installed Codex (0.163 when
// written): a thread hits a usage limit in one home, moves to a second one,
// and resuming it there sends the whole earlier history to the model.
func TestRealCodexContinuesAMovedThreadInAnotherHome(t *testing.T) {
	lab := newCodexMoveLab(t)
	thread := lab.thread(t, "Remember the word KUMQUAT")
	attempt := uuid.NewString()
	events := lab.run(t, lab.from, thread, "LIMIT_NOW write the notes", attempt)
	limits := eventsOf(events, "limit")
	if len(limits) != 1 || limits[0]["kind"] != "session" || resetOf(limits[0]) != lab.provider.resets || str(events[len(events)-1]["type"]) != "error" {
		t.Fatal("Codex's usage limit was not reported", events)
	}
	if meters := eventsOf(events, "usage"); len(meters) == 0 || meters[len(meters)-1]["blocked"] != true {
		t.Fatal("The limit snapshot was not forwarded", events)
	}

	moveID := uuid.NewString()
	receipt := lab.move(t, moveID, thread, attempt, false)
	if !receipt.AttemptRecorded || receipt.AttemptHadOutput || len(receipt.Files) == 0 || !isFile(receipt.To.Path) {
		t.Fatalf("%+v", receipt)
	}

	before := len(lab.provider.requests())
	events = lab.run(t, lab.to, thread, "Answer my last message", uuid.NewString())
	if str(events[len(events)-1]["type"]) != "done" {
		t.Fatal("The moved thread did not continue", events)
	}
	requests := lab.provider.requests()[before:]
	if len(requests) != 1 {
		t.Fatal("Expected one model request on the new home", len(requests))
	}
	history := jsonValue(requests[0]["input"])
	for _, want := range []string{"Remember the word KUMQUAT", "CAMP_OK", "LIMIT_NOW write the notes", "Answer my last message"} {
		if !strings.Contains(history, want) {
			t.Fatal("The earlier history did not reach the model", want, history)
		}
	}
	if strings.Count(history, "LIMIT_NOW write the notes") != 1 {
		t.Fatal("The limited prompt was sent twice", history)
	}
	// Re-running the move is a no-op, and the stale copy is fenced.
	lab.move(t, moveID, thread, attempt, false)
	stale, emit := turnOutput()
	err := lab.a.runConversation(lab.ctx, conversationRequest{Session: Session{Provider: "Codex", Root: lab.from, CWD: lab.project, SessionID: thread}, Prompt: "Keep going here"}, nil, emit)
	if err == nil || err.Error() != errSessionMoved.Error() {
		t.Fatal("The moved-away copy ran", err, *stale)
	}
}

// When the new account refuses the moved thread's encrypted reasoning, the
// strip retry rewrites the copy and Codex continues from it, without the
// failed attempt and without any reasoning item, from a rollout shorter than
// the one it last read. Camp's chat, read from Codex's history projection,
// keeps every reply after the retry.
func TestRealCodexContinuesAfterTheEncryptedStripRetry(t *testing.T) {
	lab := newCodexMoveLab(t)
	thread := lab.thread(t, "THINK about the word KUMQUAT")
	attempt := uuid.NewString()
	lab.run(t, lab.from, thread, "LIMIT_NOW write the notes", attempt)
	moveID := uuid.NewString()
	lab.move(t, moveID, thread, attempt, false)

	lab.provider.mu.Lock()
	lab.provider.refuse = true
	lab.provider.mu.Unlock()
	before := len(lab.provider.requests())
	continuation := uuid.NewString()
	events := lab.run(t, lab.to, thread, "Answer my last message", continuation)
	if str(events[len(events)-1]["type"]) != "error" || len(eventsOf(events, "limit")) != 0 {
		t.Fatal("The other account was expected to refuse the encrypted history", events)
	}
	if !strings.Contains(jsonValue(lab.provider.requests()[before]["input"]), "gAAAA-account-a") {
		t.Fatal("Codex did not replay the encrypted reasoning; this check needs another shape")
	}

	receipt := lab.move(t, moveID, thread, attempt, true)
	if receipt.StrippedItems == 0 || !receipt.AttemptRecorded || receipt.AttemptHadOutput {
		t.Fatalf("%+v", receipt)
	}
	before = len(lab.provider.requests())
	events = lab.run(t, lab.to, thread, "Answer my last message", continuation)
	if str(events[len(events)-1]["type"]) != "done" {
		t.Fatal("The stripped thread did not continue", events)
	}
	history := jsonValue(lab.provider.requests()[before]["input"])
	if strings.Contains(history, "gAAAA-account-a") || strings.Contains(history, `"reasoning"`) || strings.Count(history, "Answer my last message") != 1 ||
		!strings.Contains(history, "KUMQUAT") || !strings.Contains(history, "LIMIT_NOW write the notes") {
		t.Fatal("Wrong history after the strip", history)
	}
	if events := lab.run(t, lab.to, thread, "Second turn please", uuid.NewString()); str(events[len(events)-1]["type"]) != "done" {
		t.Fatal("The next turn failed", events)
	}
	value, err := lab.a.Transcript(lab.ctx, Session{Provider: "Codex", Root: lab.to, CWD: lab.project, SessionID: thread}, 200)
	if err != nil {
		t.Fatal(err)
	}
	data, _ := json.Marshal(value)
	var transcript struct{ Messages []Message }
	_ = json.Unmarshal(data, &transcript)
	replies, continued := 0, 0
	for _, m := range transcript.Messages {
		if m.Role == "assistant" {
			replies++
		}
		if m.Role == "user" && m.Text == "Answer my last message" {
			continued++
			if m.ClientID != continuation {
				t.Fatal("The retried prompt lost its attempt id", m)
			}
		}
	}
	if replies != 3 || continued != 1 {
		t.Fatalf("The chat after the strip retry has %d replies and %d continuations: %+v", replies, continued, transcript.Messages)
	}
}
