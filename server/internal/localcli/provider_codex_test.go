package localcli

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/teslashibe/capybara-camp/server/internal/config"
)

// The contract test for provider profiles: the installed codex app-server,
// Camp's launch flags and proxy, and a local fake Responses endpoint. Codex
// behaviour here is version-sensitive, so this runs whenever codex exists.
func TestRealCodexRunsAProviderProfileThroughTheProxy(t *testing.T) {
	if testing.Short() {
		t.Skip("drives the installed Codex CLI")
	}
	if _, err := exec.LookPath("codex"); err != nil {
		t.Skip("codex is not installed")
	}
	base, _ := filepath.EvalSymlinks(t.TempDir())
	home := filepath.Join(base, "home")
	cwd := filepath.Join(home, "project")
	if err := os.MkdirAll(cwd, 0700); err != nil {
		t.Fatal(err)
	}
	a := New(config.Local{Home: home, UsersDir: filepath.Join(base, "users"), Support: filepath.Join(base, "support"),
		Environment: []string{"PATH=" + os.Getenv("PATH"), "HOME=" + home, "LANG=en_US.UTF-8", "VENICE_API_KEY=ambient-venice-key"}})
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	if err := a.requireProviderCodex(ctx, home); err != nil {
		t.Skip(err)
	}

	fake := newFakeProvider(t, fakeModels)
	var processes sync.Once
	var environment string
	fake.failure = func(path string) (int, string, bool) {
		// Read every process environment while Codex waits on the provider.
		processes.Do(func() {
			out, _ := exec.Command("/bin/ps", "-A", "-E", "-ww", "-o", "pid=,command=").Output()
			environment = string(out)
		})
		return 0, "", false
	}
	result, err := runProvider(t, a, "provider-save", map[string]any{"preset": "custom", "name": "Fake Lab", "base_url": fake.URL + "/v1", "headers": map[string]string{"X-Team": "camp"},
		"key": fakeProviderKey, "models": []string{"fake/coder-1", "fake/chat-2"}})
	requireApprovalOK(t, err)
	root, account := str(object(result["profile"])["profile"]), str(object(result["profile"])["key_account"])
	environment, processes = "", sync.Once{}
	before := len(fake.responses())

	events, emit := turnOutput()
	requireApprovalOK(t, a.runConversation(ctx, conversationRequest{Session: Session{Provider: "Codex", Root: root, CWD: cwd}, Prompt: "Say hello", NewSession: true, ProviderKey: fakeProviderKey, ProviderKeyAccount: account}, nil, emit))
	thread, reply := "", ""
	for _, event := range *events {
		if event["type"] == "session" {
			thread = str(event["sessionID"])
		}
		if event["type"] == "text" {
			reply = str(event["text"])
		}
		if event["type"] == "error" {
			t.Fatal("Codex failed the text turn", event)
		}
	}
	if !validSessionID(thread) || reply != "CAMP_OK" || str((*events)[len(*events)-1]["type"]) != "done" {
		t.Fatal("Text turn failed", *events)
	}
	if environment == "" {
		t.Fatal("Codex never called the provider")
	}
	// Only this test's processes count: another process on the Mac may
	// mention the test key in its own arguments.
	found := false
	for _, line := range strings.Split(environment, "\n") {
		if strings.Contains(line, base) && (strings.Contains(line, fakeProviderKey) || strings.Contains(line, "ambient-venice-key")) {
			t.Fatal("A provider key is readable in a process environment", line)
		}
		if strings.Contains(line, "CODEX_HOME="+root) && strings.Contains(line, providerTokenEnv+"=") {
			found = true
		}
	}
	if !found {
		t.Fatal("Codex's environment should hold the per-launch bearer")
	}

	// Resume the same thread with project tools: one exec_command round trip
	// in a read-only sandbox, with the session's model restored.
	permissions := PermissionSettings{"sandbox": "read-only", "approval": "never"}
	resumed := Session{Provider: "Codex", Root: root, CWD: cwd, SessionID: thread, Model: "fake/chat-2"}
	approved, err := a.executionContext(ctx, resumed, permissions)
	requireApprovalOK(t, err)
	events, emit = turnOutput()
	requireApprovalOK(t, a.runConversation(ctx, conversationRequest{Session: resumed, Prompt: "Run pwd and tell me the directory", Mode: "implementation", ExecutionApproved: true,
		ExecutionContext: approved.Fingerprint, Permissions: permissions, ProviderKey: fakeProviderKey, ProviderKeyAccount: account}, nil, emit))
	reply = ""
	ran := false
	for _, event := range *events {
		if event["type"] == "text" {
			reply = str(event["text"])
		}
		ran = ran || event["type"] == "activity" && strings.Contains(str(event["text"]), "pwd")
		if event["type"] == "error" {
			t.Fatal("Codex failed the tool turn", event)
		}
	}
	if !ran || !strings.HasPrefix(reply, "Tool said: ") || !strings.Contains(reply, "project") {
		t.Fatal("The exec_command round trip failed", *events)
	}

	requests := fake.responses()[before:]
	if len(requests) != 3 {
		t.Fatal("Expected one text request and two tool-turn requests", len(requests))
	}
	for index, request := range requests {
		model := "fake/coder-1"
		if index > 0 {
			model = "fake/chat-2"
		}
		if request.Body["model"] != model {
			t.Fatal("Codex sent the wrong model", index, request.Body["model"])
		}
		if request.Header.Get("Authorization") != "Bearer "+fakeProviderKey || request.Header.Get("X-Team") != "camp" || request.Body["client_metadata"] != nil {
			t.Fatal("The proxy did not apply the key and headers", request.Header)
		}
		for name := range request.Header {
			lower := strings.ToLower(name)
			if strings.HasPrefix(lower, "x-codex-") || lower == "session-id" || lower == "thread-id" || lower == "x-client-request-id" {
				t.Fatal("Codex identity reached the provider", name)
			}
		}
		if object(request.Body["reasoning"])["summary"] != nil {
			t.Fatal("Reasoning summaries must stay off", request.Body["reasoning"])
		}
		if reasoning, ok := request.Body["reasoning"].(map[string]any); ok && len(reasoning) == 0 {
			t.Fatal("An empty reasoning object reached the provider")
		}
		// The new session's chat turn must not leave a chat-only instruction
		// in the thread for the implementation turns that follow.
		if strings.Contains(jsonValue(request.Body["input"]), "chat-only preview") {
			t.Fatal("A chat-only instruction reached a provider turn", index)
		}
		for _, tool := range array(request.Body["tools"]) {
			if kind := str(object(tool)["type"]); kind != "function" {
				t.Fatal("Codex sent a tool third-party providers reject", object(tool))
			}
		}
	}
	tools := []string{}
	for _, tool := range array(requests[1].Body["tools"]) {
		tools = append(tools, str(object(tool)["name"]))
	}
	output := array(requests[2].Body["input"])
	if !slices.Contains(tools, "exec_command") || str(object(output[len(output)-1])["type"]) != "function_call_output" {
		t.Fatal("The tool round trip did not reach the provider", tools)
	}

	// model/list comes from Camp's catalog, not the bundled OpenAI list.
	record, err := readProviderRecord(root)
	requireApprovalOK(t, err)
	proxy, err := startProviderProxy(record.BaseURL, fakeProviderKey, record.Headers)
	requireApprovalOK(t, err)
	defer proxy.Close()
	session := Session{Provider: "Codex", Root: root, CWD: cwd}
	connection, err := a.connect(ctx, session, append([]string{"codex", "app-server", "--stdio"}, providerLaunchFlags(*record, root, proxy.BaseURL())...), false, a.providerEnvironment(session, proxy.token))
	requireApprovalOK(t, err)
	defer connection.Close()
	_, err = connection.RPC("initialize", map[string]any{"clientInfo": map[string]any{"name": "capybara_camp", "version": campVersion}, "capabilities": map[string]any{"experimentalApi": true}}, 0)
	requireApprovalOK(t, err)
	requireApprovalOK(t, connection.Write(map[string]any{"method": "initialized", "params": map[string]any{}}))
	list, err := connection.RPC("model/list", map[string]any{}, 0)
	requireApprovalOK(t, err)
	ids := []string{}
	for _, model := range array(list["data"]) {
		ids = append(ids, str(object(model)["id"]))
	}
	if !slices.Equal(ids, []string{"fake/coder-1", "fake/chat-2"}) {
		t.Fatal("model/list must list exactly Camp's catalog", ids)
	}

	// A provider that echoes the key in an error: Codex reports it, saves it
	// in its rollout and Camp shows it, so the proxy must redact it.
	fake.failure = func(path string) (int, string, bool) {
		return 401, `{"error":{"message":"Invalid API key: ` + fakeProviderKey + `"}}`, strings.HasSuffix(path, "/responses")
	}
	events, emit = turnOutput()
	_ = a.runConversation(ctx, conversationRequest{Session: Session{Provider: "Codex", Root: root, CWD: cwd, SessionID: thread, Model: "fake/coder-1"}, Prompt: "Again", ProviderKey: fakeProviderKey, ProviderKeyAccount: account}, nil, emit)
	if text := jsonValue(*events); strings.Contains(text, fakeProviderKey) || !strings.Contains(text, "[key]") {
		t.Fatal("An echoed key reached Camp's events", text)
	}
	assertNoKeyOnDisk(t, root, fakeProviderKey)
}
