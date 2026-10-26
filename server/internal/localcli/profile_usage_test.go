package localcli

import (
	"bufio"
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

// runUsageCodexFixture is a Codex app-server that answers only the account
// reads. Shapes follow codex 0.163 (account-shapes.log and account.rs). Any
// other request, including a thread or turn, fails the probe.
func runUsageCodexFixture() {
	home := filepath.Base(os.Getenv("CODEX_HOME"))
	if !slices.Contains(os.Args, "app-server") {
		os.Exit(7)
	}
	decoder := json.NewDecoder(os.Stdin)
	encoder := json.NewEncoder(os.Stdout)
	for {
		var request map[string]any
		if decoder.Decode(&request) != nil {
			return
		}
		method := str(request["method"])
		captureFixture(map[string]any{"kind": "codex", "home": home, "method": method, "params": request["params"]})
		if request["id"] == nil {
			continue
		}
		reply := func(result any) { _ = encoder.Encode(map[string]any{"id": request["id"], "result": result}) }
		switch method {
		case "initialize":
			reply(map[string]any{"userAgent": "fixture/0.163.0"})
		case "account/read":
			if object(request["params"])["refreshToken"] != false {
				os.Exit(8)
			}
			switch home {
			case ".codex-out":
				reply(map[string]any{"account": nil, "requiresOpenaiAuth": true})
			case ".codex-key":
				reply(map[string]any{"account": map[string]any{"type": "apiKey"}, "requiresOpenaiAuth": false})
			default:
				reply(map[string]any{"account": map[string]any{"type": "chatgpt", "email": "person@example.com", "planType": "promax"}, "requiresOpenaiAuth": true})
			}
		case "account/rateLimits/read":
			if home == ".codex-broken" {
				_ = encoder.Encode(map[string]any{"id": request["id"], "error": map[string]any{"code": -32600, "message": "codex account authentication required to read rate limits"}})
				continue
			}
			used, allowed, reached, credits := 26, true, any(nil), false
			account := "account-main"
			if home == ".codex-pipeline" || home == ".codex-credits" {
				used, allowed, reached = 100, false, "rate_limit_reached"
			}
			if home == ".codex-credits" {
				account, credits = "account-credits", true
			}
			if home == ".codex-twin" {
				account = "account-main"
			}
			snapshot := map[string]any{"limitId": "codex", "limitName": nil, "primary": map[string]any{"usedPercent": used, "windowDurationMins": 10080, "resetsAt": 4102444800},
				"secondary": nil, "credits": map[string]any{"hasCredits": credits, "unlimited": false, "balance": "0"}, "planType": "promax", "rateLimitReachedType": reached}
			reply(map[string]any{"ordinaryUsageAllowed": allowed, "rateLimits": snapshot, "rateLimitsByLimitId": map[string]any{"codex": snapshot}, "accountId": account})
		default:
			os.Exit(9)
		}
	}
}

// runUsageClaudeFixture answers safe-mode auth status and the get_usage
// control request (2.1.306 shapes). A user message would be a model request.
func runUsageClaudeFixture() {
	config := os.Getenv("CLAUDE_CONFIG_DIR")
	profile := filepath.Base(config)
	if config == "" {
		profile = ".claude"
	}
	if slices.Contains(os.Args, "auth") {
		if !slices.Contains(os.Args, "--safe-mode") || !slices.Contains(os.Args, "status") {
			os.Exit(7)
		}
		if profile == ".claude-out" {
			_ = json.NewEncoder(os.Stdout).Encode(map[string]any{"loggedIn": false, "authMethod": "none", "apiProvider": "firstParty"})
			os.Exit(1)
		}
		_ = json.NewEncoder(os.Stdout).Encode(map[string]any{"loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty", "email": "person@example.com", "orgId": "org-" + profile, "subscriptionType": "max"})
		return
	}
	for _, flag := range []string{"--safe-mode", "--no-session-persistence", "--strict-mcp-config"} {
		if !slices.Contains(os.Args, flag) {
			os.Exit(7)
		}
	}
	scanner := bufio.NewScanner(os.Stdin)
	for scanner.Scan() {
		var message map[string]any
		if json.Unmarshal(scanner.Bytes(), &message) != nil {
			continue
		}
		captureFixture(map[string]any{"kind": "claude", "profile": profile, "type": message["type"], "request": message["request"]})
		if str(message["type"]) != "control_request" || str(object(message["request"])["subtype"]) != "get_usage" {
			os.Exit(9)
		}
		usage := map[string]any{"subscription_type": "max", "rate_limits_available": true, "behaviors": nil,
			"rate_limits": map[string]any{"five_hour": map[string]any{"utilization": 93, "resets_at": "2100-01-01T00:00:00.000Z"}, "seven_day": map[string]any{"utilization": 41, "resets_at": "2100-01-03T00:00:00Z"},
				"seven_day_opus": nil, "seven_day_sonnet": nil, "model_scoped": []any{map[string]any{"display_name": "Fable", "utilization": 12, "resets_at": "2100-01-02T00:00:00Z"}}}}
		if profile == ".claude-work" {
			usage = map[string]any{"subscription_type": nil, "rate_limits_available": false, "rate_limits": nil}
		}
		_ = json.NewEncoder(os.Stdout).Encode(map[string]any{"type": "control_response", "response": map[string]any{"subtype": "success", "request_id": message["request_id"], "response": usage}})
	}
}

func usageFixture(t *testing.T, provider string) (*App, string) {
	t.Helper()
	a := providerFixture(t, "usage-"+strings.ToLower(provider))
	capture := filepath.Join(t.TempDir(), "capture.jsonl")
	a.Config.Environment = append(a.Config.Environment, "CAMP_LOCAL_TEST_CAPTURE="+capture)
	return a, capture
}

func runProfileUsage(t *testing.T, a *App, profiles ...map[string]string) map[string]ProfileUsage {
	t.Helper()
	data, _ := json.Marshal(map[string]any{"profiles": profiles})
	value, err := a.Run(t.Context(), "profile-usage", strings.NewReader(string(data)))
	if err != nil {
		t.Fatal(err)
	}
	encoded, _ := json.Marshal(value)
	var result struct {
		Profiles []ProfileUsage `json:"profiles"`
	}
	if err := json.Unmarshal(encoded, &result); err != nil || len(result.Profiles) != len(profiles) {
		t.Fatal(string(encoded), err)
	}
	byRoot := map[string]ProfileUsage{}
	for _, profile := range result.Profiles {
		byRoot[filepath.Base(profile.Root)] = profile
	}
	return byRoot
}

func usageCalls(t *testing.T, path string) []map[string]any {
	t.Helper()
	data, _ := os.ReadFile(path)
	result := []map[string]any{}
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		var value map[string]any
		if json.Unmarshal([]byte(line), &value) == nil && value["kind"] != "launch" {
			result = append(result, value)
		}
	}
	return result
}

func TestProfileUsageReadsCodexAccountsWithoutModelRequests(t *testing.T) {
	a, capture := usageFixture(t, "Codex")
	for _, name := range []string{".codex", ".codex-pipeline", ".codex-out", ".codex-key", ".codex-broken", ".codex-twin", ".codex-provider", ".codex-credits"} {
		if err := os.MkdirAll(filepath.Join(a.Config.Home, name, "sessions"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	record, _ := newProviderRecord("openrouter", "", "", nil)
	data, _ := json.Marshal(record)
	write(t, filepath.Join(a.Config.Home, ".codex-provider", providerRecordFile), string(data))
	profiles := []map[string]string{}
	for _, name := range []string{".codex", ".codex-pipeline", ".codex-out", ".codex-key", ".codex-broken", ".codex-twin", ".codex-provider", ".codex-credits"} {
		profiles = append(profiles, map[string]string{"provider": "Codex", "root": filepath.Join(a.Config.Home, name)})
	}
	profiles = append(profiles, map[string]string{"provider": "Codex", "root": filepath.Join(a.Config.Home, "unknown")})
	result := runProfileUsage(t, a, profiles...)

	main := result[".codex"]
	if !main.SignedIn || main.Auth != "chatgpt" || main.AccountKey == nil || *main.AccountKey != "codex:account-main" || *main.Email != "person@example.com" || *main.Plan != "promax" ||
		main.UsageAllowed == nil || !*main.UsageAllowed || main.Blocked || main.UsageSource != "live" || len(main.Windows) != 1 || main.Windows[0].Kind != "weekly" || main.Windows[0].UsedPercent != 26 || main.CheckedAt == 0 {
		t.Fatalf("%+v", main)
	}
	limited := result[".codex-pipeline"]
	if !limited.Blocked || limited.ResetsAt == nil || *limited.ResetsAt != 4102444800 || *limited.UsageAllowed {
		t.Fatalf("%+v", limited)
	}
	// Credits keep the account working past its plan windows.
	if credits := result[".codex-credits"]; credits.Blocked || credits.ResetsAt != nil || len(credits.Windows) != 1 || credits.Windows[0].UsedPercent != 100 {
		t.Fatalf("A profile with credits was blocked: %+v", credits)
	}
	if twin := result[".codex-twin"]; twin.AccountKey == nil || *twin.AccountKey != *main.AccountKey {
		t.Fatal("Profiles on one account must share its key", twin)
	}
	if out := result[".codex-out"]; out.SignedIn || out.Auth != "none" || out.AccountKey != nil || out.Error != "" {
		t.Fatalf("%+v", out)
	}
	if key := result[".codex-key"]; !key.SignedIn || key.Auth != "apiKey" || key.AccountKey != nil {
		t.Fatalf("%+v", key)
	}
	if broken := result[".codex-broken"]; broken.Error == "" || broken.AccountKey == nil || *broken.AccountKey != "codex-email:person@example.com" || len(broken.Windows) != 0 {
		t.Fatalf("%+v", broken)
	}
	if provider := result[".codex-provider"]; provider.Auth != "provider" || provider.SignedIn {
		t.Fatalf("%+v", provider)
	}
	if unknown := result["unknown"]; unknown.Error != "Camp doesn't know this profile" {
		t.Fatalf("%+v", unknown)
	}
	for _, call := range usageCalls(t, capture) {
		if !slices.Contains([]string{"initialize", "initialized", "account/read", "account/rateLimits/read"}, str(call["method"])) || call["home"] == ".codex-provider" {
			t.Fatal("The usage probe sent more than account reads", call)
		}
	}
}

func TestProfileUsageReadsClaudeAccountsWithoutModelRequests(t *testing.T) {
	a, capture := usageFixture(t, "Claude")
	for _, name := range []string{".claude", ".claude-work", ".claude-out"} {
		if err := os.MkdirAll(filepath.Join(a.Config.Home, name, "projects", "-work"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	// The default profile's descriptor is ~/.claude.json; other profiles keep
	// their own. Neither holds a token.
	write(t, filepath.Join(a.Config.Home, ".claude.json"), `{"numStartups":3,"oauthAccount":{"accountUuid":"account-a","organizationUuid":"org-.claude","emailAddress":"person@example.com","billingType":"stripe_subscription"}}`)
	write(t, filepath.Join(a.Config.Home, ".claude-work", ".claude.json"), `{"oauthAccount":{"accountUuid":"account-b","organizationUuid":"org-.claude-work","emailAddress":"person@example.com"}}`)
	// The work profile's usage is unavailable live; its transcripts still say
	// it is limited until a future reset.
	future := time.Now().Add(3 * time.Hour).Unix()
	stale := time.Now().Add(-time.Hour).Unix()
	lines := []string{
		`{"type":"assistant","isApiErrorMessage":true,"apiError":"usage_limit_reached","timestamp":"` + time.Now().Add(-48*time.Hour).UTC().Format(time.RFC3339Nano) + `","apiErrorParams":{"rate_limit_info":{"rateLimitType":"five_hour","resetsAt":` + itoa(stale) + `}},"message":{"model":"<synthetic>"}}`,
		`{"type":"assistant","isApiErrorMessage":true,"apiError":"usage_limit_reached","timestamp":"` + time.Now().Add(-time.Minute).UTC().Format(time.RFC3339Nano) + `","apiErrorParams":{"rate_limit_info":{"rateLimitType":"seven_day","resetsAt":` + itoa(future) + `}},"message":{"model":"<synthetic>"}}`,
		`{"type":"assistant","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"You've hit your weekly limit · resets Oct 24 at 11pm (America/Los_Angeles)"}]}}`,
	}
	write(t, filepath.Join(a.Config.Home, ".claude-work", "projects", "-work", "6f0c5e1a-0000-4000-8000-000000000001.jsonl"), strings.Join(lines, "\n")+"\n")
	result := runProfileUsage(t, a, map[string]string{"provider": "Claude", "root": filepath.Join(a.Config.Home, ".claude")},
		map[string]string{"provider": "Claude", "root": filepath.Join(a.Config.Home, ".claude-work")}, map[string]string{"provider": "Claude", "root": filepath.Join(a.Config.Home, ".claude-out")})

	main := result[".claude"]
	if !main.SignedIn || main.Auth != "claude.ai" || main.AccountKey == nil || *main.AccountKey != "claude:org-.claude:account-a" || *main.Plan != "max" || main.Blocked || main.UsageSource != "live" ||
		len(main.Windows) != 3 || main.Windows[0].Kind != "session" || main.Windows[0].UsedPercent != 93 || main.Windows[0].ResetsAt != 4102444800 || main.Windows[1].Kind != "weekly" || main.Windows[2].Kind != "model" || main.Windows[2].Name != "Fable" {
		t.Fatalf("%+v", main)
	}
	work := result[".claude-work"]
	if work.AccountKey == nil || *work.AccountKey != "claude:org-.claude-work:account-b" || !work.Blocked || work.ResetsAt == nil || *work.ResetsAt != future || work.UsageSource != "transcript" || work.Windows[0].Kind != "weekly" {
		t.Fatalf("%+v", work)
	}
	if out := result[".claude-out"]; out.SignedIn || out.AccountKey != nil || out.Error != "" {
		t.Fatalf("%+v", out)
	}
	asked := 0
	for _, call := range usageCalls(t, capture) {
		if call["type"] != "control_request" || str(object(call["request"])["subtype"]) != "get_usage" || object(call["request"])["skip_behaviors"] != true {
			t.Fatal("The usage probe sent more than get_usage", call)
		}
		asked++
	}
	if asked != 2 {
		t.Fatal("get_usage should run once per signed-in subscription profile", asked)
	}
}

func itoa(n int64) string { data, _ := json.Marshal(n); return string(data) }

// A Claude session that hit .claude's limit moves to .claude-work, whose live
// usage is unavailable. The old account's limit record inside the copy must
// not block .claude-work; a limit .claude-work records later still does.
func TestProfileUsageSkipsLimitsAMoveBroughtIn(t *testing.T) {
	a, _ := usageFixture(t, "Claude")
	for _, name := range []string{".claude", ".claude-work"} {
		if err := os.MkdirAll(filepath.Join(a.Config.Home, name, "projects", "-work"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	write(t, filepath.Join(a.Config.Home, ".claude-work", ".claude.json"), `{"oauthAccount":{"accountUuid":"account-b","organizationUuid":"org-.claude-work","emailAddress":"person@example.com"}}`)
	id := "6f0c5e1a-0000-4000-8000-0000000000aa"
	limit := func(at time.Time, resets int64) string {
		return `{"type":"assistant","isApiErrorMessage":true,"apiError":"usage_limit_reached","timestamp":"` + at.UTC().Format(time.RFC3339Nano) + `","apiErrorParams":{"rate_limit_info":{"rateLimitType":"seven_day","resetsAt":` + itoa(resets) + `}},"message":{"model":"<synthetic>","content":[{"type":"text","text":"You've hit your weekly limit"}]}}`
	}
	old := time.Now().Add(5 * 24 * time.Hour).Unix()
	write(t, filepath.Join(a.Config.Home, ".claude", "projects", "-work", id+".jsonl"),
		`{"type":"user","uuid":"`+moveAttempt+`","sessionId":"`+id+`","message":{"role":"user","content":"Write the notes"},"timestamp":"`+time.Now().Add(-time.Minute).UTC().Format(time.RFC3339Nano)+`"}`+"\n"+limit(time.Now().Add(-2*time.Second), old)+"\n")
	a.isolated = true
	request, _ := json.Marshal(map[string]any{"moveID": uuid.NewString(), "attemptID": moveAttempt, "from": map[string]any{"provider": "Claude", "root": filepath.Join(a.Config.Home, ".claude"), "sessionID": id}, "to": map[string]any{"root": filepath.Join(a.Config.Home, ".claude-work")}})
	if _, err := a.Run(t.Context(), "session-move", bytes.NewReader(request)); err != nil {
		t.Fatal(err)
	}
	a.isolated = false
	work := runProfileUsage(t, a, map[string]string{"provider": "Claude", "root": filepath.Join(a.Config.Home, ".claude-work")})[".claude-work"]
	if work.Blocked || work.UsageSource != "none" {
		t.Fatalf("The old account's limit blocked the destination: %+v", work)
	}
	resets := time.Now().Add(3 * time.Hour).Unix()
	copied := filepath.Join(a.Config.Home, ".claude-work", "projects", "-work", id+".jsonl")
	write(t, copied, readText(t, copied)+limit(time.Now().Add(2*time.Second), resets)+"\n")
	work = runProfileUsage(t, a, map[string]string{"provider": "Claude", "root": filepath.Join(a.Config.Home, ".claude-work")})[".claude-work"]
	if !work.Blocked || work.ResetsAt == nil || *work.ResetsAt != resets || work.UsageSource != "transcript" {
		t.Fatalf("The destination's own limit was missed: %+v", work)
	}
}
