package localcli

import (
	"bufio"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"
)

type fixtureCapture struct {
	Kind        string         `json:"kind"`
	Args        []string       `json:"args"`
	Environment []string       `json:"environment"`
	Method      string         `json:"method"`
	Params      map[string]any `json:"params"`
}

func readCaptures(t *testing.T, path string) []fixtureCapture {
	t.Helper()
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	result := []fixtureCapture{}
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 64<<10), 4<<20)
	for scanner.Scan() {
		var capture fixtureCapture
		if json.Unmarshal(scanner.Bytes(), &capture) == nil {
			result = append(result, capture)
		}
	}
	_ = os.Remove(path)
	return result
}

func captured(captures []fixtureCapture, kind, method string) fixtureCapture {
	for _, capture := range captures {
		if capture.Kind == kind && capture.Method == method {
			return capture
		}
	}
	return fixtureCapture{}
}

var proxyBaseURL = regexp.MustCompile(`^http://127\.0\.0\.1:\d+/v1$`)

func TestProviderLaunchesUseTheProxyFlagsAndModel(t *testing.T) {
	fake := newFakeProvider(t, fakeModels)
	a := providerApp(t)
	result, err := runProvider(t, a, "provider-save", map[string]any{"preset": "custom", "name": "My Lab", "base_url": fake.URL + "/v1", "key": fakeProviderKey, "models": []string{"fake/coder-1", "fake/chat-2"}})
	requireApprovalOK(t, err)
	root, account := str(object(result["profile"])["profile"]), str(object(result["profile"])["key_account"])
	a.Config.Environment = append(slices.Clone(a.Config.Environment)[:1], "CAMP_LOCAL_TEST_PROCESS=conversation-codex", "GORACE=atexit_sleep_ms=0", "CAMP_LOCAL_TEST_FLOW=provider",
		"CAMP_LOCAL_TEST_CAPTURE="+filepath.Join(a.Config.Home, "capture.jsonl"), "VENICE_API_KEY=ambient-venice-key", "HF_TOKEN=ambient-hf-token", "CAMP_PROVIDER_TOKEN=stale-token")
	capture := filepath.Join(a.Config.Home, "capture.jsonl")
	cwd := filepath.Join(a.Config.Home, "project")
	requireApprovalOK(t, os.MkdirAll(cwd, 0700))
	before := len(fake.responses())

	events, emit := turnOutput()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	request := conversationRequest{Session: Session{Provider: "Codex", Root: root, CWD: cwd}, Prompt: "Hello", NewSession: true, ProviderKey: fakeProviderKey, ProviderKeyAccount: account}
	requireApprovalOK(t, a.runConversation(ctx, request, nil, emit))
	var session, settings, text map[string]any
	for _, event := range *events {
		switch event["type"] {
		case "session":
			session = event
		case "settings":
			settings = event
		case "text":
			text = event
		}
	}
	if session["sessionID"] != "created" || session["id"] != "Codex:"+root+":created" || session["sourceID"] != "Codex:"+root {
		t.Fatal("A new session must report Camp's ids so the app can select it", session)
	}
	if settings["model"] != "fake/coder-1" || text["text"] != "proxied CAMP_OK" || str((*events)[len(*events)-1]["type"]) != "done" {
		t.Fatal("The profile default model or the proxy path failed", *events)
	}
	captures := readCaptures(t, capture)
	launch := captured(captures, "launch", "")
	joined := strings.Join(launch.Args, " ")
	match := regexp.MustCompile(`model_providers\.custom-my-lab=\{name="custom-my-lab",base_url="([^"]+)",env_key="CAMP_PROVIDER_TOKEN",request_max_retries=4,stream_max_retries=5\}`).FindStringSubmatch(joined)
	if match == nil || !proxyBaseURL.MatchString(match[1]) || strings.Contains(joined, fake.URL) {
		t.Fatal("Codex must reach the provider only through the loopback proxy", launch.Args)
	}
	for _, flag := range []string{`model_provider="custom-my-lab"`, `model_catalog_json="` + root + `/camp-models.json"`, `model_reasoning_summary="none"`, `web_search="disabled"`, "features.multi_agent=false", "features.multi_agent_v2=false",
		"features.plugins=false", "features.remote_plugin=false", "features.apps=false", "features.skill_search=false", "features.tool_suggest=false", "check_for_update_on_startup=false", "analytics.enabled=false", `shell_environment_policy.exclude=["CAMP_PROVIDER_TOKEN"]`} {
		if !slices.Contains(launch.Args, flag) {
			t.Fatal("Missing launch setting", flag, launch.Args)
		}
	}
	token := ""
	for _, entry := range launch.Environment {
		if strings.Contains(entry, fakeProviderKey) || strings.HasPrefix(entry, "VENICE_API_KEY=") || strings.HasPrefix(entry, "HF_TOKEN=") {
			t.Fatal("A provider key reached Codex's environment", entry)
		}
		if value, ok := strings.CutPrefix(entry, providerTokenEnv+"="); ok {
			token = value
		}
	}
	if len(token) != 64 || token == "stale-token" || !slices.Contains(launch.Environment, "CODEX_HOME="+root) {
		t.Fatal("Codex must hold only a fresh per-launch bearer", token)
	}
	start := captured(captures, "rpc", "thread/start").Params
	providers := object(object(start["config"])["model_providers"])
	if start["model"] != "fake/coder-1" || start["modelProvider"] != "custom-my-lab" || object(providers["custom-my-lab"])["base_url"] != match[1] || object(providers["custom-my-lab"])["env_key"] != providerTokenEnv || object(start["config"])["features.shell_tool"] != false {
		t.Fatal("thread/start must carry the model and provider", start)
	}
	if _, ok := start["developerInstructions"]; ok {
		t.Fatal("thread/start keeps developer instructions for good; a chat-only line would follow later implementation turns", start)
	}
	if turn := captured(captures, "rpc", "turn/start").Params; turn["model"] != "fake/coder-1" {
		t.Fatal(turn)
	}
	sent := fake.responses()
	if len(sent) != before+1 || sent[len(sent)-1].Header.Get("Authorization") != "Bearer "+fakeProviderKey || sent[len(sent)-1].Header.Get("X-Codex-Turn-Metadata") != "" || sent[len(sent)-1].Body["client_metadata"] != nil {
		t.Fatal("The proxy must swap the bearer for the key and strip Codex identity", sent[len(sent)-1])
	}

	// Implementation resume: the session's model is restored and the
	// approved context includes the provider definition.
	permissions := PermissionSettings{"sandbox": "read-only", "approval": "never"}
	resumed := Session{Provider: "Codex", Root: root, CWD: cwd, SessionID: "created", Model: "fake/chat-2"}
	approved, err := a.executionContext(ctx, resumed, permissions)
	requireApprovalOK(t, err)
	events, emit = turnOutput()
	requireApprovalOK(t, a.runConversation(ctx, conversationRequest{Session: resumed, Prompt: "Continue", Mode: "implementation", ExecutionApproved: true, ExecutionContext: approved.Fingerprint, Permissions: permissions, ProviderKey: fakeProviderKey, ProviderKeyAccount: account}, nil, emit))
	captures = readCaptures(t, capture)
	resume := captured(captures, "rpc", "thread/resume").Params
	if resume["model"] != "fake/chat-2" || resume["modelProvider"] != "custom-my-lab" || object(object(resume["config"])["model_providers"])["custom-my-lab"] == nil || resume["sandbox"] != "read-only" {
		t.Fatal("thread/resume must restore the session's model and provider", resume)
	}
	if turn := captured(captures, "rpc", "turn/start").Params; turn["model"] != "fake/chat-2" {
		t.Fatal(turn)
	}
	if args := captured(captures, "launch", "").Args; !slices.Contains(args, `model_provider="custom-my-lab"`) || args[0] != "app-server" || slices.Contains(args, "features.view_image=false") || slices.Contains(args, "features.shell_tool=false") {
		t.Fatal("Implementation launches need the provider flags and keep their tools", args)
	}

	// A new name or default model leaves the approval alone; Camp names the
	// model on every launch and Codex never sees the label.
	_, err = runProvider(t, a, "provider-save", map[string]any{"profile": root, "name": "Renamed Lab", "models": []string{"fake/chat-2", "fake/coder-1"}})
	requireApprovalOK(t, err)
	if same, err := a.executionContext(ctx, resumed, permissions); err != nil || same.Fingerprint != approved.Fingerprint || providerDefaultModel(root) != "fake/chat-2" {
		t.Fatal("A rename or a new default model must not reset implementation approval", err)
	}
	_, err = runProvider(t, a, "provider-save", map[string]any{"profile": root, "headers": map[string]string{"X-Team": "other"}})
	requireApprovalOK(t, err)
	changed, err := a.executionContext(ctx, resumed, permissions)
	requireApprovalOK(t, err)
	if changed.Fingerprint == approved.Fingerprint {
		t.Fatal("A changed provider definition must invalidate implementation approval")
	}

	for _, bad := range []struct {
		request conversationRequest
		message string
	}{
		{conversationRequest{Session: resumed, Prompt: "Hi", ProviderKey: fakeProviderKey, TeammateRequest: true}, "doesn't run teammates' requests"},
		{conversationRequest{Session: resumed, Prompt: "Hi", Mode: "implementation", ExecutionApproved: true, Permissions: PermissionSettings{"reviewer": "auto_review"}, ProviderKey: fakeProviderKey, ProviderKeyAccount: account}, "Automatic review needs an OpenAI model"},
		{conversationRequest{Session: Session{Provider: "Codex", Root: a.Config.Home, CWD: cwd, SessionID: "plain"}, Prompt: "Hi", ProviderKey: fakeProviderKey}, "doesn't use a provider API key"},
		{conversationRequest{Session: resumed, Prompt: "Hi", ProviderKey: "has space", ProviderKeyAccount: account}, "Add this provider's API key"},
		// A key read for another account never follows a rewritten record.
		{conversationRequest{Session: resumed, Prompt: "Hi", ProviderKey: fakeProviderKey, ProviderKeyAccount: "venice@" + root}, "This provider profile changed"},
		{conversationRequest{Session: resumed, Prompt: "Hi", ProviderKey: fakeProviderKey}, "This provider profile changed"},
		{conversationRequest{Session: resumed, Prompt: "Hi", ProviderKey: fakeProviderKey, ProviderKeyAccount: account, History: []HistorySource{{ID: "a", Title: "A", Revision: "1"}}}, "Attached sessions don't work"},
		{conversationRequest{Session: resumed, Prompt: "Hi", ProviderKey: fakeProviderKey, ProviderKeyAccount: account,
			Context: json.RawMessage(`[{"id":"a","title":"A","revision":"1","messages":[{"id":"m","role":"user","text":"hi"}]}]`)}, "Attached sessions don't work"},
	} {
		if err := a.runConversation(ctx, bad.request, nil, emit); err == nil || !strings.Contains(err.Error(), bad.message) {
			t.Fatal(bad.message, err)
		}
	}
	if _, err := os.Stat(capture); err == nil {
		t.Fatal("A refused request launched Codex")
	}
	if _, err := a.executionContext(ctx, resumed, PermissionSettings{"reviewer": "auto_review"}); err == nil {
		t.Fatal("auto_review was approved for a provider profile")
	}
}

func TestProviderPresetsNeedKeysAndTheProbeNeedsNoProxy(t *testing.T) {
	a := providerApp(t)
	root := filepath.Join(a.Config.Home, ".codex-huggingface")
	write(t, filepath.Join(root, providerRecordFile), `{"version":1,"preset":"huggingface","name":"Hugging Face","provider_id":"huggingface","base_url":"https://router.huggingface.co/v1","headers":{},"key_account":"huggingface@`+root+`","models_updated_at":""}`)
	requireApprovalOK(t, writeProviderCatalog(root, []ProviderModel{typedProviderModel("openai/gpt-oss-120b")}))
	session := Session{Provider: "Codex", Root: root, CWD: a.Config.Home, SessionID: "one"}
	if err := a.runConversation(context.Background(), conversationRequest{Session: session, Prompt: "Hi"}, nil, func(map[string]any) error { return nil }); err == nil || err.Error() != "Add this provider's API key in Model providers before sending" {
		t.Fatal(err)
	}
	write(t, filepath.Join(a.Config.Home, ".codex-damaged", providerRecordFile), `{"version":1,"preset":"venice"}`)
	damaged := Session{Provider: "Codex", Root: filepath.Join(a.Config.Home, ".codex-damaged"), CWD: a.Config.Home, SessionID: "one"}
	if err := a.runConversation(context.Background(), conversationRequest{Session: damaged, Prompt: "Hi", ProviderKey: fakeProviderKey}, nil, func(map[string]any) error { return nil }); err == nil || !strings.Contains(err.Error(), "damaged") {
		t.Fatal("A damaged provider profile must not launch as a plain Codex profile", err)
	}
	flags := providerLaunchFlags(providerRecord{Preset: "huggingface", Name: "Hugging Face", ProviderID: "huggingface"}, root, "https://router.huggingface.co/v1")
	if !slices.Contains(flags, "features.view_image=false") {
		t.Fatal("Hugging Face rejects array tool outputs", flags)
	}

	a = providerFixture(t, "rpc")
	a.Config.Home = filepath.Dir(root)
	capture := filepath.Join(t.TempDir(), "capture.jsonl")
	a.Config.Environment = append(a.Config.Environment, "CAMP_LOCAL_TEST_CAPTURE="+capture)
	catalog, err := a.permissionCatalog(context.Background(), session)
	requireApprovalOK(t, err)
	if !slices.Equal(catalog.Reviewers, []string{"user"}) {
		t.Fatal("auto_review must not be offered for provider profiles", catalog.Reviewers)
	}
	launch := captured(readCaptures(t, capture), "launch", "")
	if !slices.Contains(launch.Args, `model_providers.huggingface={name="huggingface",base_url="https://router.huggingface.co/v1",env_key="CAMP_PROVIDER_TOKEN",request_max_retries=4,stream_max_retries=5}`) {
		t.Fatal("The permissions probe uses the upstream URL and no proxy", launch.Args)
	}
	for _, entry := range launch.Environment {
		if strings.HasPrefix(entry, providerTokenEnv+"=") {
			t.Fatal("The permissions probe needs no bearer", entry)
		}
	}
}
