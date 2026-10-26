package localcli

import (
	"bufio"
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// labFrames reads frames captured in build/failover-research/limit-lab. Codex
// frames come from codex 0.163.0 against a mock provider; Claude subscriber
// frames follow the 2.1.306 schema and its transcripts' field names.
func labFrames(t *testing.T, name string) map[string][]map[string]any {
	t.Helper()
	file, err := os.Open(filepath.Join("testdata", "usage-limits", name))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	result := map[string][]map[string]any{}
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 1<<16), 1<<20)
	for scanner.Scan() {
		var record struct {
			Label string          `json:"label"`
			Frame json.RawMessage `json:"frame"`
		}
		if err := json.Unmarshal(scanner.Bytes(), &record); err != nil {
			t.Fatal(err)
		}
		var frame map[string]any
		decoder := json.NewDecoder(bytes.NewReader(record.Frame))
		decoder.UseNumber()
		if decoder.Decode(&frame) == nil && frame != nil {
			result[record.Label] = append(result[record.Label], frame)
		}
	}
	return result
}

func eventsOf(events []map[string]any, kind string) []map[string]any {
	result := []map[string]any{}
	for _, event := range events {
		if str(event["type"]) == kind {
			result = append(result, event)
		}
	}
	return result
}

func resetOf(event map[string]any) int64 {
	n, _ := integer(event["resetsAt"])
	return n
}

// The lab clock: frames were captured at 1792975988 (Oct 25 2026, 5:53 PM PDT).
var labNow = time.Unix(1792975988, 0)

func TestCodexLimitDetectionFromLabFrames(t *testing.T) {
	frames := labFrames(t, "codex-frames.jsonl")
	cases := map[string]struct {
		kind   string
		resets int64
	}{
		"ok85": {}, "throttle": {}, "streamrl": {},
		"limit5h":   {"session", 1792983187},
		"limitweek": {"weekly", 1793235187},
		"midturn":   {"session", 1792983187},
		"quota":     {"quota", 0},
	}
	for label, want := range cases {
		t.Run(label, func(t *testing.T) {
			limits := &codexLimits{}
			var events []map[string]any
			for _, frame := range frames[label] {
				params := object(frame["params"])
				switch str(frame["method"]) {
				case "account/rateLimits/updated":
					if event := limits.update(params); event != nil {
						events = append(events, event)
					}
				case "error":
					if params["willRetry"] == false {
						if event := limits.failure(object(params["error"]), "error", labNow); event != nil {
							events = append(events, event)
						}
					}
				case "turn/completed":
					if event := limits.failure(object(object(params["turn"])["error"]), "result", labNow); event != nil {
						events = append(events, event)
					}
				}
			}
			found := eventsOf(events, "limit")
			if want.kind == "" {
				if len(found) != 0 {
					t.Fatal("A throttle or success became a limit", found)
				}
				return
			}
			if len(found) != 1 || found[0]["kind"] != want.kind || resetOf(found[0]) != want.resets || found[0]["source"] != "error" || found[0]["provider"] != "Codex" {
				t.Fatal("Wrong limit", found)
			}
			if want.resets == 0 && found[0]["resetsAt"] != nil {
				t.Fatal("A limit without a reset reported one", found)
			}
			if !strings.Contains(str(found[0]["message"]), "’") && want.kind != "quota" {
				t.Fatal("The provider message changed", found)
			}
		})
	}
	// The meter: windows by length, blocked only at 100%.
	limits := &codexLimits{}
	var meter map[string]any
	for _, frame := range frames["ok85"] {
		if str(frame["method"]) == "account/rateLimits/updated" {
			meter = limits.update(object(frame["params"]))
		}
	}
	windows := array(meter["windows"])
	if meter["type"] != "usage" || meter["blocked"] != false || len(windows) != 2 || object(windows[0])["kind"] != "session" || object(windows[0])["usedPercent"] != float64(85) ||
		object(windows[0])["windowMinutes"] != int64(300) || object(windows[1])["kind"] != "weekly" || object(windows[1])["resetsAt"] != int64(1793235187) {
		t.Fatal("Wrong usage meter", meter)
	}
}

func TestCodexLimitClassifiesWindowsByLengthAndMergesSparseUpdates(t *testing.T) {
	limits := &codexLimits{}
	// One plan reports its weekly window as primary with no secondary.
	limits.update(map[string]any{"rateLimits": map[string]any{"limitId": "codex", "primary": map[string]any{"usedPercent": json.Number("40"), "windowDurationMins": json.Number("10080"), "resetsAt": json.Number("1793524241")}, "secondary": nil, "planType": "promax"}})
	event := limits.update(map[string]any{"rateLimits": map[string]any{"limitId": "codex", "primary": map[string]any{"usedPercent": json.Number("100"), "windowDurationMins": json.Number("10080"), "resetsAt": json.Number("1793524241")}, "rateLimitReachedType": "rate_limit_reached"}})
	if event["blocked"] != true || object(array(event["windows"])[0])["kind"] != "weekly" {
		t.Fatal("The weekly primary window was misclassified", event)
	}
	limit := limits.failure(map[string]any{"message": "You’ve hit your usage limit. Try again at Oct 30th, 2026 9:30 AM.", "codexErrorInfo": "usageLimitExceeded"}, "result", labNow)
	if limit["kind"] != "weekly" || resetOf(limit) != 1793524241 || limit["source"] != "result" {
		t.Fatal(limit)
	}
	if limits.failure(map[string]any{"codexErrorInfo": "usageLimitExceeded"}, "result", labNow) != nil {
		t.Fatal("One turn reported its limit twice")
	}
	// Null windows from provider profiles mean unknown, not 0%.
	if event := (&codexLimits{}).update(map[string]any{"rateLimits": map[string]any{"limitId": "codex", "primary": nil, "secondary": nil}}); event != nil {
		t.Fatal("Null windows produced a meter", event)
	}
	// A model bucket limit.
	limits = &codexLimits{}
	limits.update(map[string]any{"rateLimits": map[string]any{"limitId": "codex_bengal", "limitName": "GPT-5.5 Bengal", "primary": map[string]any{"usedPercent": json.Number("100"), "windowDurationMins": json.Number("300"), "resetsAt": json.Number("1792983187")}}})
	limit = limits.failure(map[string]any{"message": "You’ve hit your usage limit for GPT-5.5 Bengal. Switch to another model now, or try again at 7:53 PM.", "codexErrorInfo": "usageLimitExceeded"}, "error", labNow)
	if limit["kind"] != "model" || resetOf(limit) != 1792983187 {
		t.Fatal(limit)
	}
	// Workspace credits have no reset.
	limits = &codexLimits{}
	limits.update(map[string]any{"rateLimits": map[string]any{"limitId": "codex", "rateLimitReachedType": "workspace_owner_credits_depleted"}})
	limit = limits.failure(map[string]any{"message": "Your workspace is out of credits. Add credits to continue.", "codexErrorInfo": "usageLimitExceeded"}, "error", labNow)
	if limit["kind"] != "credits" || limit["resetsAt"] != nil {
		t.Fatal(limit)
	}
	// Credits or an unlimited plan keep the account working past a full
	// window; spent workspace credits block whatever the balance says.
	full := map[string]any{"usedPercent": json.Number("100"), "windowDurationMins": json.Number("300"), "resetsAt": json.Number("1792983187")}
	for _, credits := range []map[string]any{{"hasCredits": true, "unlimited": false}, {"hasCredits": false, "unlimited": true}} {
		event := (&codexLimits{}).update(map[string]any{"rateLimits": map[string]any{"limitId": "codex", "primary": full, "rateLimitReachedType": "rate_limit_reached", "credits": credits}})
		if event["blocked"] != false {
			t.Fatal("Credits cover the work", credits, event)
		}
	}
	if event := (&codexLimits{}).update(map[string]any{"rateLimits": map[string]any{"limitId": "codex", "primary": full, "credits": map[string]any{"hasCredits": false, "unlimited": false}}}); event["blocked"] != true {
		t.Fatal("A full window without credits must block", event)
	}
	if event := (&codexLimits{}).update(map[string]any{"rateLimits": map[string]any{"limitId": "codex", "primary": map[string]any{"usedPercent": json.Number("10"), "windowDurationMins": json.Number("300")},
		"rateLimitReachedType": "workspace_member_credits_depleted", "credits": map[string]any{"hasCredits": true}}}); event["blocked"] != true {
		t.Fatal("Spent workspace credits must block", event)
	}
	for _, info := range []any{map[string]any{"responseTooManyFailedAttempts": map[string]any{"httpStatusCode": 429}}, "rateLimitExceeded", nil} {
		if (&codexLimits{}).failure(map[string]any{"message": "You’ve hit your usage limit.", "codexErrorInfo": info}, "error", labNow) != nil {
			t.Fatal("Not a usage limit", info)
		}
	}
}

func TestCodexResetTextFallback(t *testing.T) {
	pacific, err := time.LoadLocation("America/Los_Angeles")
	if err != nil {
		t.Skip("no zone data")
	}
	now := time.Date(2026, 10, 25, 17, 53, 0, 0, pacific)
	for message, want := range map[string]time.Time{
		"You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at 7:53 PM.": time.Date(2026, 10, 25, 19, 53, 0, 0, pacific),
		"Error running remote compact task: You've hit your usage limit. Try again at Oct 28th, 2026 5:53 PM.":                                                                      time.Date(2026, 10, 28, 17, 53, 0, 0, pacific),
		"You’ve hit your usage limit. To get more access now, send a request to your admin or try again at 12:05 AM.":                                                               time.Date(2026, 10, 26, 0, 5, 0, 0, pacific),
		"You’ve hit your usage limit. Try again at Nov 1st, 2026 12:00 PM.":                                                                                                         time.Date(2026, 11, 1, 12, 0, 0, 0, pacific),
	} {
		at, ok := parseCodexReset(message, now, pacific)
		if !ok || at != want.Unix() {
			t.Fatal(message, time.Unix(at, 0).In(pacific))
		}
	}
	for _, message := range []string{"You’ve hit your usage limit. Try again later.", "try again at noon.", ""} {
		if _, ok := parseCodexReset(message, now, pacific); ok {
			t.Fatal("Parsed", message)
		}
	}
	// Without a snapshot the text decides, in the helper's own zone.
	local := time.Now().In(time.Local)
	soon := local.Add(2 * time.Hour).Truncate(time.Minute)
	hour := soon.Hour() % 12
	if hour == 0 {
		hour = 12
	}
	meridiem := map[bool]string{true: "PM", false: "AM"}[soon.Hour() >= 12]
	text := "You’ve hit your usage limit. Try again at " + time.Date(2000, 1, 1, hour, soon.Minute(), 0, 0, time.UTC).Format("3:04") + " " + meridiem + "."
	limit := (&codexLimits{}).failure(map[string]any{"message": text, "codexErrorInfo": "usageLimitExceeded"}, "error", local)
	if limit["kind"] != "session" || resetOf(limit) != soon.Unix() {
		t.Fatal(limit, soon)
	}
}

func TestClaudeResetText(t *testing.T) {
	pacific, err := time.LoadLocation("America/Los_Angeles")
	if err != nil {
		t.Skip("no zone data")
	}
	now := time.Date(2026, 10, 24, 12, 0, 0, 0, pacific)
	for text, want := range map[string]time.Time{
		"You've hit your weekly limit · resets Oct 24 at 11pm (America/Los_Angeles)":                     time.Unix(1792908000, 0),
		"You've hit your weekly limit · resets Oct 24, 11pm (America/Los_Angeles)":                       time.Unix(1792908000, 0),
		"You've hit your session limit · resets 1:40pm (America/Los_Angeles)":                            time.Date(2026, 10, 24, 13, 40, 0, 0, pacific),
		"You've hit your session limit · resets 2:30am (America/Los_Angeles) · progress saved":           time.Date(2026, 10, 25, 2, 30, 0, 0, pacific),
		"You've hit your weekly limit · resets Jan 2, 2027 at 9am (UTC)":                                 time.Date(2027, 1, 2, 9, 0, 0, 0, time.UTC),
		"You've hit your Opus limit · resets Oct 26 at 1pm (America/Los_Angeles)":                        time.Date(2026, 10, 26, 13, 0, 0, 0, pacific),
		"You've hit your weekly limit · resets Oct 20 at 1pm (America/Los_Angeles)":                      time.Date(2027, 10, 20, 13, 0, 0, 0, pacific),
		"You've hit your session limit · resets 12am (America/Argentina/Buenos_Aires)":                   time.Date(2026, 10, 25, 0, 0, 0, 0, mustZone(t, "America/Argentina/Buenos_Aires")),
		"You've hit your session limit · resets 12pm (America/Los_Angeles)":                              time.Date(2026, 10, 24, 12, 0, 0, 0, pacific),
		"You've hit your weekly limit · resets Oct 24 at 11:15pm (America/Los_Angeles) · progress saved": time.Date(2026, 10, 24, 23, 15, 0, 0, pacific),
	} {
		at, ok := parseClaudeReset(text, now)
		if !ok || at != want.Unix() {
			t.Fatal(text, time.Unix(at, 0).In(pacific), want.In(pacific))
		}
	}
	for _, text := range []string{"You've hit your weekly limit", "API Error: Request rejected (429) · This request would exceed your account's rate limit. Please try again later.", "resets Oct 24 at 11pm (Not/AZone)"} {
		if _, ok := parseClaudeReset(text, now); ok {
			t.Fatal("Parsed", text)
		}
	}
}

func mustZone(t *testing.T, name string) *time.Location {
	location, err := time.LoadLocation(name)
	if err != nil {
		t.Skip("no zone data")
	}
	return location
}

// The detectors run inside the real drivers: a limit is reported before the
// failed result, which stays as it was.
func TestCodexTurnReportsLimitBeforeItsFailure(t *testing.T) {
	limitNow = func() time.Time { return labNow }
	t.Cleanup(func() { limitNow = time.Now })
	frames := labFrames(t, "codex-frames.jsonl")
	f := &turnFixture{}
	for _, frame := range frames["limit5h"] {
		params := object(frame["params"])
		delete(params, "threadId")
		delete(params, "turnId")
		if turn := object(params["turn"]); turn != nil {
			turn["id"] = "active"
		}
		f.events = append(f.events, frame)
	}
	events, emit := turnOutput()
	attempt := "2c9e6f1a-5b7d-4a3e-9c1f-0d8e7b6a5c4d"
	requireApprovalOK(t, codexTurn(f, conversationRequest{Session: Session{SessionID: "original", CWD: "/tmp"}, Mode: "chat", Prompt: "Hello", AttemptID: attempt}, nil, emit))
	if start := f.calls[3]; start.method != "turn/start" || start.params["clientUserMessageId"] != attempt {
		t.Fatal("The attempt marker was not sent", start)
	}
	kinds := []string{}
	for _, event := range *events {
		kinds = append(kinds, str(event["type"]))
	}
	got := strings.Join(kinds, ",")
	if got != "settings,started,usage,usage,limit,error" {
		t.Fatal(got)
	}
	limit, failure := (*events)[4], (*events)[5]
	if limit["kind"] != "session" || resetOf(limit) != 1792983187 || limit["source"] != "error" || !strings.Contains(str(failure["message"]), "usage limit") {
		t.Fatal(limit, failure)
	}
	meter := (*events)[3]
	if meter["blocked"] != true || len(array(meter["windows"])) != 2 {
		t.Fatal(meter)
	}
}

func TestClaudeTurnReportsLimitsWithoutShowingThemAsReplies(t *testing.T) {
	frames := labFrames(t, "claude-frames.jsonl")
	attempt := "6f0c5e1a-2b3c-4d5e-8f9a-0b1c2d3e4f5a"
	run := func(label string) []map[string]any {
		f := &turnFixture{events: []map[string]any{{"type": "system", "subtype": "init", "model": "claude-opus-5-5"}}}
		for _, frame := range frames[label] {
			delete(frame, "session_id")
			f.events = append(f.events, frame)
		}
		if str(f.events[len(f.events)-1]["type"]) != "result" {
			f.events = append(f.events, map[string]any{"type": "result", "is_error": false, "result": "Done"})
		}
		events, emit := turnOutput()
		requireApprovalOK(t, claudeTurn(f, conversationRequest{Session: Session{SessionID: "session"}, Mode: "chat", Prompt: "Hello", AttemptID: attempt}, nil, emit))
		if len(f.sent) == 0 || f.sent[0]["uuid"] != attempt {
			t.Fatal("The attempt marker was not the user message id", f.sent)
		}
		return *events
	}
	events := run("weekly")
	limits := eventsOf(events, "limit")
	if len(limits) != 1 || limits[0]["kind"] != "weekly" || resetOf(limits[0]) != 1792908000 || limits[0]["source"] != "error" || limits[0]["provider"] != "Claude" {
		t.Fatal(limits)
	}
	if len(eventsOf(events, "text")) != 0 || str(events[len(events)-1]["type"]) != "error" {
		t.Fatal("The limit text became a reply, or the failure was lost", events)
	}
	for _, label := range []string{"result-only", "legacy"} {
		limits = eventsOf(run(label), "limit")
		if len(limits) != 1 || limits[0]["kind"] != "session" || limits[0]["source"] != "result" || resetOf(limits[0]) <= time.Now().Unix() {
			t.Fatal(label, limits)
		}
	}
	for _, label := range []string{"apikey-429", "apikey-throttle", "subagent", "model-says"} {
		events = run(label)
		if len(eventsOf(events, "limit")) != 0 {
			t.Fatal("Not a limit", label, events)
		}
	}
	if texts := eventsOf(run("model-says"), "text"); len(texts) == 0 || !strings.HasPrefix(str(texts[0]["text"]), "You've hit your weekly limit") {
		t.Fatal("The model's own words were dropped")
	}
	meters := eventsOf(run("rate-warning"), "usage")
	windows := array(meters[0]["windows"])
	if len(meters) != 1 || meters[0]["warning"] != true || meters[0]["blocked"] != false || len(windows) != 2 || object(windows[0])["kind"] != "session" || number(object(windows[0])["usedPercent"]) != 93 || object(windows[1])["kind"] != "weekly" {
		t.Fatal(meters)
	}
	if meters = eventsOf(run("rate-overage"), "usage"); meters[0]["blocked"] != false {
		t.Fatal("Paid overage keeps working", meters)
	}
	if meters = eventsOf(run("rate-rejected"), "usage"); meters[0]["blocked"] != true || number(object(array(meters[0]["windows"])[0])["usedPercent"]) != 102 {
		t.Fatal(meters)
	}
	// One model's own window leaves the account free for other models.
	model := claudeUsage(map[string]any{"type": "rate_limit_event", "rate_limit_info": map[string]any{"status": "rejected", "rateLimitType": "seven_day_opus", "utilization": json.Number("1.01"), "resetsAt": json.Number("1793524241")}})
	if model["blocked"] != false || object(array(model["windows"])[0])["kind"] != "model" {
		t.Fatal("A model window blocked the account", model)
	}
}

func TestConversationRejectsMalformedAttemptIdentity(t *testing.T) {
	a := fixture(t)
	for _, attempt := range []string{"camp-attempt", "2C9E6F1A-5B7D-4A3E-9C1F-0D8E7B6A5C4D", "00000000-0000-0000-0000-000000000000"} {
		err := a.runConversation(t.Context(), conversationRequest{Session: Session{Provider: "Codex", SessionID: "thread", Root: "/missing", CWD: "/missing"}, Prompt: "Hello", AttemptID: attempt}, nil, func(map[string]any) error { return nil })
		if err == nil || err.Error() != "Invalid attempt identity" {
			t.Fatal(attempt, err)
		}
	}
}
