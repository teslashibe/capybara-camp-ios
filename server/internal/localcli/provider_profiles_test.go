package localcli

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/pelletier/go-toml/v2"
)

const fakeProviderKey = "sk-test-camp-provider-0123456789"

func runProvider(t *testing.T, a *App, action string, value any) (map[string]any, error) {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	result, err := a.Run(context.Background(), action, bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	encoded, _ := json.Marshal(result)
	var decoded map[string]any
	_ = json.Unmarshal(encoded, &decoded)
	return decoded, nil
}

func providerApp(t *testing.T) *App {
	t.Helper()
	a := providerFixture(t, "reply")
	requireApprovalOK(t, os.MkdirAll(a.Config.Home, 0700))
	a.Config.Home, _ = filepath.EvalSymlinks(a.Config.Home)
	return a
}

// usePreset points a preset at a local fake for the duration of a test.
func usePreset(t *testing.T, id, baseURL string) {
	t.Helper()
	original := providerPresets[id]
	changed := original
	changed.BaseURL = baseURL
	providerPresets[id] = changed
	t.Cleanup(func() { providerPresets[id] = original })
}

func assertNoKeyOnDisk(t *testing.T, root, key string) {
	t.Helper()
	requireApprovalOK(t, filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		data, err := os.ReadFile(path)
		if err == nil && bytes.Contains(data, []byte(key)) {
			t.Fatal("The provider key was written to disk", path)
		}
		return err
	}))
}

func TestProviderProfileLifecycle(t *testing.T) {
	fake := newFakeProvider(t, fakeModels)
	a := providerApp(t)
	home, _ := filepath.EvalSymlinks(a.Config.Home)
	users := filepath.Join(home, ".codex-custom-my-lab")
	write(t, filepath.Join(users, "sessions", "keep.jsonl"), "{}\n")

	if _, err := runProvider(t, a, "provider-save", map[string]any{"preset": "custom", "baseURL": fake.URL}); err == nil {
		t.Fatal("A misspelled field was accepted")
	}
	result, err := runProvider(t, a, "provider-save", map[string]any{"preset": "custom", "name": "My Lab", "base_url": fake.URL + "/v1/", "headers": map[string]string{"X-Team": "camp"},
		"key": fakeProviderKey, "models": []string{"fake/coder-1", "typed/extra"}})
	requireApprovalOK(t, err)
	profile := object(result["profile"])
	root := str(profile["profile"])
	if root != home+"/.codex-custom-my-lab-2" || object(result["check"])["ok"] != true || object(result["check"])["model"] != "fake/coder-1" {
		t.Fatal("The user's own folder was reused or the check was skipped", result)
	}
	// A custom endpoint's key account carries a digest of its base URL.
	digest := sha256.Sum256([]byte(fake.URL + "/v1"))
	account := "custom-my-lab@" + root + "#" + hex.EncodeToString(digest[:6])
	if profile["source_id"] != "Codex:"+root || profile["provider_id"] != "custom-my-lab" || profile["base_url"] != fake.URL+"/v1" || profile["key_account"] != account ||
		profile["key_required"] != false || profile["default_model"] != "fake/coder-1" || len(array(profile["models"])) != 2 || profile["models_updated_at"] == "" {
		t.Fatal(profile)
	}
	requests := fake.recorded()
	if len(requests) != 2 || requests[0].Path != "/v1/models" || requests[1].Path != "/v1/responses" || requests[1].Header.Get("Authorization") != "Bearer "+fakeProviderKey || requests[1].Header.Get("X-Team") != "camp" {
		t.Fatal("The check did not go through the proxy with the key", requests)
	}
	if requests[1].Body["model"] != "fake/coder-1" || requests[1].Body["stream"] != true || str(object(array(requests[1].Body["tools"])[0])["type"]) != "function" {
		t.Fatal("The check must stream a request with a function tool", requests[1].Body)
	}
	info, err := os.Stat(root)
	if err != nil || info.Mode().Perm() != 0700 || !isDir(filepath.Join(root, "sessions")) || detectProvider(root) != "Codex" {
		t.Fatal("A new profile must be private and visible before its first turn", info, err)
	}
	for _, name := range []string{providerRecordFile, providerModelsFile, "config.toml"} {
		if info, err := os.Stat(filepath.Join(root, name)); err != nil || info.Mode().Perm() != 0600 {
			t.Fatal(name, info, err)
		}
	}
	var record map[string]any
	requireApprovalOK(t, readJSON(filepath.Join(root, providerRecordFile), &record))
	if !reflect.DeepEqual(record, map[string]any{"version": float64(1), "preset": "custom", "name": "My Lab", "provider_id": "custom-my-lab", "base_url": fake.URL + "/v1",
		"headers": map[string]any{"X-Team": "camp"}, "key_account": account, "models_updated_at": record["models_updated_at"]}) {
		t.Fatal(record)
	}
	if models := readProviderCatalog(root); len(models) != 2 || models[0].ContextWindow != 65536 || models[1].ID != "typed/extra" {
		t.Fatal(models)
	}
	var config map[string]any
	data, _ := os.ReadFile(filepath.Join(root, "config.toml"))
	requireApprovalOK(t, toml.Unmarshal(data, &config))
	block := object(object(config["model_providers"])["custom-my-lab"])
	if config["model"] != "fake/coder-1" || config["model_provider"] != "custom-my-lab" || config["model_catalog_json"] != nil || block["base_url"] != fake.URL+"/v1" || block["env_key"] != "CAMP_PROVIDER_API_KEY" ||
		object(block["http_headers"])["X-Team"] != "camp" || object(config["features"])["multi_agent"] != false || config["web_search"] != "disabled" {
		t.Fatal("config.toml must let Terminal resume the profile with the user's own key", string(data))
	}
	assertNoKeyOnDisk(t, root, fakeProviderKey)
	if entries, _ := os.ReadDir(users); len(entries) != 1 {
		t.Fatal("Camp wrote into a profile it did not create", entries)
	}

	sources, _, err := a.sources()
	requireApprovalOK(t, err)
	labels := map[string]Source{}
	for _, source := range sources {
		labels[source.Root] = source
	}
	if labels[root].Label != "My Lab" || labels[root].Provider != "Codex" || !reflect.DeepEqual(labels[root].Backend, &SourceBackend{Preset: "custom", ProviderID: "custom-my-lab", Name: "My Lab", KeyAccount: account}) ||
		labels[users].Label != ".codex-custom-my-lab" || labels[users].Backend != nil {
		t.Fatal("Sources must show the profile name and keep the Codex provider", labels)
	}
	if session := makeSession(labels[root], "thread", "Hello", home, "", 1); session.SourceLabel != "My Lab" || session.Backend == nil {
		t.Fatal(session)
	}
	listed, err := runProvider(t, a, "provider-profiles", nil)
	requireApprovalOK(t, err)
	if profiles := array(listed["profiles"]); len(profiles) != 1 || object(profiles[0])["profile"] != root {
		t.Fatal(listed)
	}

	result, err = runProvider(t, a, "provider-save", map[string]any{"profile": root, "name": "Lab Two"})
	requireApprovalOK(t, err)
	if object(result["profile"])["provider_id"] != "custom-my-lab" || object(result["profile"])["name"] != "Lab Two" || result["check"] != nil || len(fake.recorded()) != 2 {
		t.Fatal("A rename must keep the provider id and needs no check", result)
	}
	if data, _ := os.ReadFile(filepath.Join(root, "config.toml")); !strings.Contains(string(data), `name = 'custom-my-lab'`) || strings.Contains(string(data), "Lab Two") {
		t.Fatal("Codex's provider name is the provider id, never the label", string(data))
	}
	if _, err := runProvider(t, a, "provider-save", map[string]any{"profile": root, "preset": "venice"}); err == nil || !strings.Contains(err.Error(), "can't change") {
		t.Fatal("A profile's provider changed", err)
	}

	if _, err := runProvider(t, a, "provider-models", map[string]any{"profile": root, "key": fakeProviderKey}); err == nil || err.Error() != "This provider profile changed. Open Model providers to check it" {
		t.Fatal("A key must name the account it was read from", err)
	}
	result, err = runProvider(t, a, "provider-models", map[string]any{"profile": root, "key": fakeProviderKey, "key_account": account})
	requireApprovalOK(t, err)
	if len(array(result["candidates"])) != 2 || !reflect.DeepEqual(result["selected"], []any{"fake/coder-1", "typed/extra"}) {
		t.Fatal(result)
	}
	result, err = runProvider(t, a, "provider-models", map[string]any{"profile": root, "key": fakeProviderKey, "key_account": account, "models": []string{"fake/chat-2"}})
	requireApprovalOK(t, err)
	if !reflect.DeepEqual(result["selected"], []any{"fake/chat-2"}) || providerDefaultModel(root) != "fake/chat-2" {
		t.Fatal(result)
	}
	if data, _ := os.ReadFile(filepath.Join(root, "config.toml")); !strings.Contains(string(data), `model = 'fake/chat-2'`) {
		t.Fatal(string(data))
	}

	// A new base URL names a new key account, so the old key stays behind
	// and a key read for the old account is refused.
	result, err = runProvider(t, a, "provider-save", map[string]any{"profile": root, "base_url": fake.URL + "/v2"})
	requireApprovalOK(t, err)
	moved := str(object(result["profile"])["key_account"])
	if moved == account || !strings.HasPrefix(moved, "custom-my-lab@"+root+"#") {
		t.Fatal("A new endpoint must name a new key account", moved)
	}
	if _, err := runProvider(t, a, "provider-check", map[string]any{"profile": root, "key": fakeProviderKey, "key_account": account}); err == nil || !strings.Contains(err.Error(), "changed") {
		t.Fatal("The old account's key followed the new endpoint", err)
	}
	_, err = runProvider(t, a, "provider-save", map[string]any{"profile": root, "base_url": fake.URL + "/v1"})
	requireApprovalOK(t, err)

	for _, path := range []string{users, filepath.Join(t.TempDir(), ".codex-custom-my-lab"), "relative"} {
		if _, err := runProvider(t, a, "provider-remove", map[string]any{"profile": path}); err == nil {
			t.Fatal("Camp changed a profile it did not create", path)
		}
	}
	_, err = runProvider(t, a, "provider-remove", map[string]any{"profile": root})
	requireApprovalOK(t, err)
	if isFile(filepath.Join(root, providerRecordFile)) || isFile(filepath.Join(root, providerModelsFile)) || !isFile(filepath.Join(root, "config.toml")) || !isDir(filepath.Join(root, "sessions")) {
		t.Fatal("Removing a profile unregisters it and keeps its sessions")
	}
	sources, _, _ = a.sources()
	for _, source := range sources {
		if source.Root == root && (source.Label != ".codex-custom-my-lab-2" || source.Backend != nil) {
			t.Fatal(source)
		}
	}
	listed, _ = runProvider(t, a, "provider-profiles", nil)
	if len(array(listed["profiles"])) != 0 {
		t.Fatal(listed)
	}
	// The kept config.toml still names a key variable, so ambient keys stay
	// out of Codex and Camp refuses to run the removed profile's sessions.
	a.Config.Environment = append(a.Config.Environment, "VENICE_API_KEY=ambient", "CAMP_PROVIDER_API_KEY=ambient")
	for _, entry := range a.runtimeEnvironment(Session{Provider: "Codex", Root: root}) {
		if strings.Contains(entry, "ambient") {
			t.Fatal("An ambient key reached a removed provider profile", entry)
		}
	}
	err = a.runConversation(context.Background(), conversationRequest{Session: Session{Provider: "Codex", Root: root, CWD: home, SessionID: "thread"}, Prompt: "Hi"}, nil, func(map[string]any) error { return nil })
	if err == nil || !strings.Contains(err.Error(), "was removed") {
		t.Fatal(err)
	}
}

func TestProviderCheckMapsFailuresToPlainMessages(t *testing.T) {
	fake := newFakeProvider(t, fakeModels)
	a := providerApp(t)
	closed, _ := net.Listen("tcp", "127.0.0.1:0")
	closedURL := "http://" + closed.Addr().String() + "/v1"
	closed.Close()
	data, _ := os.ReadFile(filepath.Join("testdata", "providers", "huggingface-models.json"))
	huggingFace := newFakeProvider(t, string(data))
	usePreset(t, "huggingface", huggingFace.URL+"/v1")
	usePreset(t, "venice", fake.URL+"/api/v1")
	for _, test := range []struct {
		name, preset, url, model string
		failure                  func(string) (int, string, bool)
		code, step               string
	}{
		{name: "refused", preset: "custom", failure: onResponses(http.StatusUnauthorized, `{"error":{"message":"bad key"}}`), code: "key_refused", step: "responses"},
		{name: "refused list", preset: "venice", failure: onModels(http.StatusForbidden, `{}`), code: "key_refused", step: "models"},
		{name: "scope", preset: "huggingface", failure: onResponses(http.StatusOK, `data: {"type":"response.created","response":{}}`+"\n\n"+`data: {"type":"response.failed","response":{"error":{"code":"server_error","message":"403 \"This authentication method does not have sufficient permissions to call Inference Providers on behalf of user camp\""}}}`+"\n\n"), code: "inference_scope", step: "responses"},
		{name: "credit", preset: "custom", failure: onResponses(http.StatusPaymentRequired, `{"error":"Insufficient balance"}`), code: "no_credit", step: "responses"},
		{name: "chat only", preset: "custom", failure: onResponses(http.StatusNotFound, `{"error":"Not found"}`), code: "no_responses_api", step: "responses"},
		{name: "unreachable", preset: "custom", url: closedURL, code: "unreachable", step: "models"},
		{name: "no tools", preset: "venice", failure: onModels(http.StatusOK, `{"data":[{"id":"x","model_spec":{"capabilities":{"supportsFunctionCalling":false}}}]}`), code: "no_models", step: "models"},
		{name: "no model list", preset: "custom", failure: onModels(http.StatusNotFound, ""), code: "model_required", step: "responses"},
		{name: "not streaming", preset: "custom", failure: onResponses(http.StatusOK, `{"output":[]}`), code: "invalid_response", step: "responses"},
		{name: "unreadable list", preset: "venice", failure: onModels(http.StatusOK, `{"data":"x"}`), code: "invalid_models", step: "models"},
		{name: "redirect", preset: "custom", failure: func(path string) (int, string, bool) { return http.StatusFound, "", strings.HasSuffix(path, "/models") }, code: "redirect", step: "models"},
	} {
		t.Run(test.name, func(t *testing.T) {
			fake.mu.Lock()
			fake.failure = test.failure
			fake.mu.Unlock()
			huggingFace.mu.Lock()
			huggingFace.failure = test.failure
			huggingFace.mu.Unlock()
			draft := map[string]any{"preset": test.preset}
			if test.preset == "custom" {
				draft["base_url"] = fake.URL + "/v1"
				if test.url != "" {
					draft["base_url"] = test.url
				}
			}
			result, err := runProvider(t, a, "provider-check", map[string]any{"draft": draft, "key": fakeProviderKey, "model": test.model})
			requireApprovalOK(t, err)
			if result["ok"] != false || result["code"] != test.code || result["step"] != test.step || result["message"] != providerCheckMessages[test.code] {
				t.Fatal(result)
			}
		})
	}
	fake.failure = onResponses(http.StatusInternalServerError, `{"error":{"message":"upstream rejected `+fakeProviderKey+` today"}}`)
	result, err := runProvider(t, a, "provider-check", map[string]any{"draft": map[string]any{"preset": "custom", "base_url": fake.URL}, "key": fakeProviderKey})
	requireApprovalOK(t, err)
	if result["code"] != "provider_error" || result["message"] != "The provider returned an error (HTTP 500)" || result["detail"] != "upstream rejected [key] today" {
		t.Fatal("Unmapped errors must keep the provider's words without the key", result)
	}
	fake.failure = onModels(http.StatusNotFound, "")
	result, err = runProvider(t, a, "provider-check", map[string]any{"draft": map[string]any{"preset": "custom", "base_url": fake.URL}, "model": "typed/model"})
	requireApprovalOK(t, err)
	if result["ok"] != true || result["model"] != "typed/model" || fake.responses()[len(fake.responses())-1].Header.Get("Authorization") != "" {
		t.Fatal("A keyless endpoint with a typed model must pass", result)
	}
	if _, err := runProvider(t, a, "provider-check", map[string]any{"draft": map[string]any{"preset": "venice"}}); err == nil || err.Error() != "Enter the provider's API key" {
		t.Fatal(err)
	}
	data, _ = os.ReadFile(filepath.Join("testdata", "providers", "venice-models.json"))
	fake.models = string(data)
	fake.failure = onResponses(http.StatusUnauthorized, `{}`)
	if _, err := runProvider(t, a, "provider-save", map[string]any{"preset": "venice", "key": fakeProviderKey}); err == nil || err.Error() != providerCheckMessages["key_refused"] {
		t.Fatal(err)
	}
	if entries, _ := os.ReadDir(a.Config.Home); len(entries) != 1 || entries[0].Name() != "bin" {
		t.Fatal("A failed check left a profile behind", entries)
	}
	fake.failure = nil
	result, err = runProvider(t, a, "provider-save", map[string]any{"preset": "venice", "key": fakeProviderKey})
	requireApprovalOK(t, err)
	profile := object(result["profile"])
	if profile["provider_id"] != "venice" || !strings.HasSuffix(str(profile["profile"]), "/.codex-venice") || profile["key_required"] != true || len(array(profile["models"])) != 5 || profile["default_model"] != "deepseek-v4-pro-0813" {
		t.Fatal("A new preset profile starts with the provider's own coding pick", profile)
	}
	if path := fake.recorded()[len(fake.recorded())-2]; path.Path != "/api/v1/models" || path.Method != http.MethodGet {
		t.Fatal(path)
	}

	// Every tool-capable model is a candidate; only the selection is capped.
	many := []string{}
	for index := range 60 {
		many = append(many, fmt.Sprintf(`{"id":"lab/model-%02d"}`, index))
	}
	fake.models = `{"data":[` + strings.Join(many, ",") + `]}`
	result, err = runProvider(t, a, "provider-check", map[string]any{"draft": map[string]any{"preset": "custom", "base_url": fake.URL + "/v1"}})
	requireApprovalOK(t, err)
	if result["ok"] != true || len(array(result["candidates"])) != 60 {
		t.Fatal("The check must return every candidate", len(array(result["candidates"])))
	}
	ids := []string{}
	for index := range 41 {
		ids = append(ids, fmt.Sprintf("lab/model-%02d", index))
	}
	if _, err := runProvider(t, a, "provider-save", map[string]any{"preset": "custom", "base_url": fake.URL + "/v1", "models": ids}); err == nil || err.Error() != "Choose up to 40 models" {
		t.Fatal(err)
	}
}

func onResponses(status int, body string) func(string) (int, string, bool) {
	return func(path string) (int, string, bool) { return status, body, strings.HasSuffix(path, "/responses") }
}

func onModels(status int, body string) func(string) (int, string, bool) {
	return func(path string) (int, string, bool) { return status, body, strings.HasSuffix(path, "/models") }
}

func TestProviderInputsAndRecordsAreValidated(t *testing.T) {
	for _, test := range []struct {
		url, want string
	}{{"https://example.com/v1/", "https://example.com/v1"}, {"http://localhost:11434/v1", "http://localhost:11434/v1"}, {"http://127.0.0.1:1234", "http://127.0.0.1:1234"}, {"http://[::1]:8080/v1", "http://[::1]:8080/v1"}} {
		if got, err := normalizeProviderURL(test.url); err != nil || got != test.want {
			t.Fatal(test, got, err)
		}
	}
	for _, bad := range []string{"http://example.com/v1", "https://user:pass@example.com", "https://example.com/v1?key=x", "ftp://example.com", "example.com/v1", ""} {
		if _, err := normalizeProviderURL(bad); err == nil {
			t.Fatal("Unsafe base URL accepted", bad)
		}
	}
	for _, name := range []string{"Authorization", "Proxy-Authorization", "X-Api-Key", "Cookie", "X-Auth-Token", "Ocp-Apim-Subscription-Key", "x-goog-api-key", "apikey", "X-Access-Token", "Private-Token", "X-Secret", "X-Session", "X-Signature"} {
		if _, err := normalizeProviderHeaders(map[string]string{name: "x"}); err == nil || err.Error() != "Put the API key in the key field, not a header" {
			t.Fatal("A credential header was accepted", name, err)
		}
	}
	if headers, err := normalizeProviderHeaders(map[string]string{"X-Team": "camp", "OpenAI-Organization": "org"}); err != nil || len(headers) != 2 {
		t.Fatal(headers, err)
	}
	for name, want := range map[string]string{"Content-Type": "Camp sets the Content-Type header itself", "x-codex-turn-metadata": "Camp removes x-codex headers before requests leave this Mac", "Bad Header": "Header names must be plain words and values must fit on one line"} {
		if _, err := normalizeProviderHeaders(map[string]string{name: "x"}); err == nil || err.Error() != want {
			t.Fatal(name, err)
		}
	}
	if _, err := newProviderRecord("venice", "", "https://elsewhere.example/v1", nil); err == nil {
		t.Fatal("A preset accepted a different endpoint")
	}
	if _, err := newProviderRecord("openrouter", "", "", map[string]string{"X-Extra": "1"}); err == nil {
		t.Fatal("A preset accepted custom headers")
	}
	if record, err := newProviderRecord("openrouter", "", "", nil); err != nil || record.Name != "OpenRouter" || record.Headers["HTTP-Referer"] != "https://capybaracamp.com" {
		t.Fatal(record, err)
	}
	if record, err := newProviderRecord("custom", "Ünïcode Lab!!", "https://example.com", nil); err != nil || record.ProviderID != "custom-n-code-lab" {
		t.Fatal(record, err)
	}
	if providerSlug("!!!") != "endpoint" || providerSlug(strings.Repeat("ab", 40)) != strings.Repeat("ab", 16) {
		t.Fatal("Slugs must be non-empty and bounded")
	}
	if !validProviderKey(fakeProviderKey) || validProviderKey("has space") || validProviderKey("line\nbreak") {
		t.Fatal("Key validation changed")
	}

	a := providerApp(t)
	home, _ := filepath.EvalSymlinks(a.Config.Home)
	root := filepath.Join(home, ".codex-venice")
	write(t, filepath.Join(root, "sessions", ".keep"), "")
	for _, damaged := range []string{
		`{"version":1,"preset":"venice","name":"Venice AI","provider_id":"venice","base_url":"https://evil.example/v1","headers":{},"key_account":"venice@` + root + `","models_updated_at":""}`,
		`{"version":1,"preset":"venice","name":"Venice AI","provider_id":"venice","base_url":"https://api.venice.ai/api/v1","headers":{},"key_account":"venice@/elsewhere","models_updated_at":""}`,
		`{"version":1,"preset":"venice","name":"Venice AI","provider_id":"venice","base_url":"https://api.venice.ai/api/v1","headers":{},"key_account":"venice@` + root + `","models_updated_at":"","key":"x"}`,
		`{"version":2}`, `not json`,
		`{"version":1,"preset":"custom","name":"Lab","provider_id":"custom-lab","base_url":"https://example.com/v1","headers":{},"key_account":"custom-lab@` + root + `","models_updated_at":""}`,
	} {
		write(t, filepath.Join(root, providerRecordFile), damaged)
		if record, err := readProviderRecord(root); err == nil || record != nil {
			t.Fatal("A damaged record was accepted", damaged)
		}
		sources, _, _ := a.sources()
		for _, source := range sources {
			if source.Root == root && (source.Label != ".codex-venice" || source.Backend != nil) {
				t.Fatal(source)
			}
		}
		// Model providers lists it so the user can remove it.
		if listed, _ := a.providerHomes(); len(listed) != 1 || listed[0].Profile != root || listed[0].Name != ".codex-venice" || !strings.Contains(listed[0].Problem, "damaged") {
			t.Fatal("A damaged profile must be listed with its problem", listed)
		}
	}
	if _, err := runProvider(t, a, "provider-remove", map[string]any{"profile": root}); err != nil || isFile(filepath.Join(root, providerRecordFile)) || !isDir(filepath.Join(root, "sessions")) {
		t.Fatal("A damaged profile must be removable", err)
	}
	write(t, filepath.Join(root, providerRecordFile), `{"version":1,"preset":"venice","name":"Venice AI","provider_id":"venice","base_url":"https://api.venice.ai/api/v1","headers":{"X-Injected":"1"},"key_account":"venice@`+root+`","models_updated_at":""}`)
	if record, err := readProviderRecord(root); err != nil || len(record.Headers) != 0 {
		t.Fatal("Preset headers come from the preset table, not the file", record, err)
	}

	fixtureRoot, _ := filepath.EvalSymlinks(filepath.Dir(a.Config.Home))
	a.Config.FixtureRoot = filepath.Join(fixtureRoot, "elsewhere")
	requireApprovalOK(t, os.MkdirAll(a.Config.FixtureRoot, 0700))
	if _, _, err := a.managedProviderHome(root); err == nil {
		t.Fatal("A development helper changed a profile outside its fixture root")
	}
	if listed, _ := a.providerHomes(); len(listed) != 0 {
		t.Fatal(listed)
	}
	if _, err := a.createProviderHome("venice"); err == nil {
		t.Fatal("A development helper created a profile outside its fixture root")
	}
}

func TestProviderProfilesRequireCodex163(t *testing.T) {
	a := providerApp(t)
	a.Config.Environment = append(a.Config.Environment, "CAMP_LOCAL_TEST_CODEX_VERSION=0.162.9")
	_, err := runProvider(t, a, "provider-save", map[string]any{"preset": "custom", "base_url": "https://example.com/v1", "models": []string{"x"}})
	if err == nil || err.Error() != "Model provider profiles need Codex 0.163 or later. This Mac has Codex 0.162.9" {
		t.Fatal(err)
	}
	if entries, _ := os.ReadDir(a.Config.Home); len(entries) != 1 {
		t.Fatal("An old Codex still created a profile", entries)
	}
	a.Config.Environment[len(a.Config.Environment)-1] = "CAMP_LOCAL_TEST_CODEX_VERSION=1.0.0"
	requireApprovalOK(t, a.requireProviderCodex(context.Background(), a.Config.Home))
	a.Config.Environment[len(a.Config.Environment)-1] = "CAMP_LOCAL_TEST_CODEX_VERSION=unknown"
	if err := a.requireProviderCodex(context.Background(), a.Config.Home); err == nil || err.Error() != "Camp couldn't read the installed Codex version" {
		t.Fatal(err)
	}
}
