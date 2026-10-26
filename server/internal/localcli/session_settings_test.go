package localcli

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

func TestProviderReportedEffortIgnoresDefaultsAndNextTurn(t *testing.T) {
	var codex settingsReader
	feed := func(raw string) {
		var d map[string]any
		if err := json.Unmarshal([]byte(raw), &d); err != nil {
			t.Fatal(err)
		}
		codex.consume(d)
	}
	feed(`{"type":"event_msg","payload":{"thread_settings":{"model":"sol","reasoning_effort":"high","service_tier":"ultrafast"}}}`)
	feed(`{"type":"turn_context","payload":{"model":"sol","effort":"ultra"}}`)
	if codex.current.Effort != "ultra" || codex.current.Speed != "ultrafast" {
		t.Fatal(codex.current)
	}
	feed(`{"type":"event_msg","payload":{"thread_settings":{"model":"luna","reasoning_effort":"low","service_tier":"default"}}}`)
	if codex.current.Model != "sol" || codex.current.Effort != "ultra" {
		t.Fatal("next-turn settings replaced running effort", codex.current)
	}
	feed(`{"type":"turn_context","payload":{"model":"luna","effort":"low"}}`)
	if codex.current.Effort != "low" || codex.current.Speed != "standard" {
		t.Fatal(codex.current)
	}
	feed(`{"type":"turn_context","payload":{"model":"unknown"}}`)
	if codex.current.Effort != "" {
		t.Fatal("missing effort inherited previous turn")
	}
	root := t.TempDir()
	path := filepath.Join(root, "claude.jsonl")
	write(t, path, `{"type":"assistant","effort":"max","message":{"model":"claude-opus","usage":{"speed":"fast"}}}`+"\n"+`{"type":"assistant","isSidechain":true,"effort":"low","message":{"model":"child"}}`+"\n")
	actual := claudeTranscriptSettings(context.Background(), path, true)
	if actual.Effort != "max" || actual.Model != "claude-opus" || actual.Speed != "fast" {
		t.Fatal(actual)
	}
	write(t, path, `{"type":"assistant","message":{"model":"claude-opus"}}`+"\n")
	if claudeTranscriptSettings(context.Background(), path, true).Effort != "" {
		t.Fatal("unknown effort became a default")
	}
}
func TestClaudeLiveActivityReportsEffort(t *testing.T) {
	a := providerFixture(t, "reply")
	root := filepath.Join(a.Config.Home, ".claude")
	write(t, filepath.Join(root, "sessions/current.json"), `{}`)
	write(t, filepath.Join(root, "projects/p/parent.jsonl"), `{"type":"assistant","effort":"xhigh","message":{"model":"actual-opus"}}`+"\n")
	a.Config.Environment = append(a.Config.Environment, `CAMP_LOCAL_TEST_REPLY=[{"sessionId":"parent","status":"busy"}]`)
	result, err := a.Activity(context.Background(), ActivityRequest{Sources: []Source{sourceFor(root, "Claude")}})
	if err != nil || len(result.Activity) != 1 || result.Activity[0].Effort != "xhigh" || result.Activity[0].Model != "actual-opus" || result.Sessions[0].Effort != "xhigh" {
		t.Fatal(result, err)
	}
	write(t, filepath.Join(root, "projects/p/parent.jsonl"), `{"type":"attachment","attachment":{"type":"ultra_effort_enter"}}`+"\n"+`{"type":"assistant","perTurnEffort":"xhigh","message":{"model":"claude-opus-5-5"}}`+"\n")
	result, err = a.Activity(context.Background(), ActivityRequest{Sources: []Source{sourceFor(root, "Claude")}})
	if err != nil || len(result.Activity) != 1 || !result.Activity[0].Ultracode || result.Activity[0].Effort != "xhigh" || !result.Sessions[0].Ultracode {
		t.Fatal(result, err)
	}
}
func TestClaudeTurnReportsActualEffortOverRequested(t *testing.T) {
	f := &turnFixture{events: []map[string]any{
		{"type": "system", "subtype": "init", "model": "claude-opus", "effort": "high"},
		{"type": "assistant", "effort": "max", "message": map[string]any{"model": "claude-opus", "usage": map[string]any{"speed": "standard"}}},
		{"type": "result", "is_error": false},
	}}
	events, emit := turnOutput()
	requireApprovalOK(t, claudeTurn(f, conversationRequest{Session: Session{SessionID: "original"}, Mode: "chat", Effort: "low", Speed: "fast"}, nil, emit))
	var actual map[string]any
	for _, e := range *events {
		if e["type"] == "settings" {
			actual = e
		}
	}
	if actual["effort"] != "max" || actual["speed"] != "standard" {
		t.Fatal(actual)
	}
}

func TestCodexRolloutCarriesReportedEffortAcrossOutput(t *testing.T) {
	r := rolloutIndex{}
	for _, raw := range []string{
		`{"type":"session_meta","payload":{"id":"parent"}}`,
		`{"type":"event_msg","payload":{"thread_settings":{"model":"sol","reasoning_effort":"low","service_tier":"ultrafast"}}}`,
		`{"type":"turn_context","payload":{"model":"sol","effort":"ultra"}}`,
		`{"type":"event_msg","payload":{"type":"task_started","turn_id":"current"}}`,
		`{"type":"response_item","payload":{"content":[{"text":"effort=low is untrusted reply text"}]}}`,
	} {
		r.consume([]byte(raw))
	}
	if r.state != "running" || r.settings.current.Effort != "ultra" || r.settings.current.Speed != "ultrafast" {
		t.Fatal(r.state, r.settings.current)
	}
	r.consume([]byte(`{"type":"event_msg","payload":{"thread_settings":{"reasoning_effort":"medium","service_tier":"default"}}}`))
	if r.settings.current.Effort != "ultra" {
		t.Fatal("future settings replaced current run")
	}
}

func codexSettings(model, effort, tier string) string {
	return `{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"` + model + `","reasoning_effort":"` + effort + `","service_tier":"` + tier + `"}}}`
}
func codexTurnContext(model, effort string) string {
	return `{"type":"turn_context","payload":{"model":"` + model + `","effort":"` + effort + `"}}`
}

const (
	codexStarted  = `{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}`
	codexComplete = `{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn"}}`
	codexOutput   = `{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"placeholder"}]}}`
)

func TestCodexTurnTakesTheSettingsRightAfterItsStart(t *testing.T) {
	r := rolloutIndex{}
	for _, raw := range []string{`{"type":"session_meta","payload":{"id":"one"}}`, codexStarted, codexTurnContext("sol", "xhigh"), codexSettings("sol", "xhigh", "ultrafast"), codexOutput} {
		r.consume([]byte(raw))
	}
	if r.settings.current != (runtimeSettings{Model: "sol", Effort: "xhigh", Speed: "ultrafast"}) {
		t.Fatal("The first turn lost its tier", r.settings.current)
	}
	// A change later in the turn is for the next turn.
	r.consume([]byte(codexSettings("luna", "low", "priority")))
	if r.settings.current.Speed != "ultrafast" || r.settings.thread != (runtimeSettings{Model: "luna", Effort: "low", Speed: "fast"}) {
		t.Fatal(r.settings.current, r.settings.thread)
	}
	for _, raw := range []string{codexComplete, codexStarted, codexTurnContext("luna", "low"), codexOutput} {
		r.consume([]byte(raw))
	}
	if r.settings.current != (runtimeSettings{Model: "luna", Effort: "low", Speed: "fast"}) {
		t.Fatal(r.settings.current)
	}
	// One that restates the thread after a turn_context does not replace a known tier.
	r.consume([]byte(codexTurnContext("luna", "low")))
	r.consume([]byte(codexSettings("luna", "low", "default")))
	if r.settings.current.Speed != "fast" || r.settings.thread.Speed != "standard" {
		t.Fatal(r.settings.current, r.settings.thread)
	}
}

func TestCodexRolloutTierIsTheNewestSettingsEventFarFromTheEnd(t *testing.T) {
	path := filepath.Join(t.TempDir(), "rollout.jsonl")
	long := `{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"cwd":"/` + strings.Repeat("x", 100<<10) + `","service_tier":"priority"}}}`
	padding := strings.Repeat(`{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"`+strings.Repeat("y", 1000)+`"}]}}`+"\n", 1200)
	write(t, path, strings.Join([]string{codexSettings("sol", "xhigh", "default"), codexStarted, codexTurnContext("sol", "xhigh"), codexComplete, codexSettings("sol", "xhigh", "ultrafast"), codexStarted, codexTurnContext("sol", "xhigh")}, "\n")+"\n"+padding)
	if tier := codexRolloutTier(context.Background(), path); tier != "ultrafast" {
		t.Fatal(tier)
	}
	// A settings line longer than one read chunk, first in a file whose last line has no newline.
	write(t, path, long+"\n"+strings.TrimSuffix(padding, "\n"))
	if tier := codexRolloutTier(context.Background(), path); tier != "fast" {
		t.Fatal(tier)
	}
	write(t, path, codexTurnContext("sol", "xhigh")+"\n"+padding)
	if tier := codexRolloutTier(context.Background(), path); tier != "" {
		t.Fatal("A rollout without settings guessed a tier", tier)
	}
	if tier := codexRolloutTier(context.Background(), path+".missing"); tier != "" {
		t.Fatal(tier)
	}
}

func TestCodexScanShowsThreadColumnsAndRolloutTier(t *testing.T) {
	a := fixture(t)
	root := filepath.Join(a.Config.Home, ".codex")
	rollout := filepath.Join(root, "sessions", "present.jsonl")
	// The last turn ran sol at xhigh; settings changed for the next turn after it.
	write(t, rollout, strings.Join([]string{codexSettings("sol", "xhigh", "priority"), codexStarted, codexTurnContext("sol", "xhigh"), codexOutput, codexComplete, codexSettings("luna", "low", "ultrafast")}, "\n")+"\n")
	db := makeDB(t, filepath.Join(root, "state_5.sqlite"), `CREATE TABLE threads(id,title,cwd,updated_at,rollout_path,source,archived,model,reasoning_effort);
INSERT INTO threads VALUES('present','Present','/tmp',2,'`+rollout+`','cli',0,'luna','low');
INSERT INTO threads VALUES('missing','Missing','/tmp',1,'`+filepath.Join(root, "sessions", "missing.jsonl")+`','cli',0,'sol','ultra');`)
	_ = db.Close()
	scan := func() map[string]Session {
		result, err := a.Scan(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		sessions := map[string]Session{}
		for _, s := range result.Sessions {
			sessions[s.SessionID] = s
		}
		return sessions
	}
	sessions := scan()
	if s := sessions["present"]; s.Model != "luna" || s.Effort != "low" || s.Speed != "ultrafast" {
		t.Fatal(s)
	}
	if s := sessions["missing"]; s.Model != "sol" || s.Effort != "ultra" || s.Speed != "" {
		t.Fatal(s)
	}
	var cache importCache
	if err := readJSON(filepath.Join(a.Config.Support, "import-cache.json"), &cache); err != nil || cache.Version != importCacheVersion || cache.Codex[rollout].Speed != "ultrafast" || len(cache.Codex) != 1 {
		t.Fatal(cache, err)
	}
	f, err := os.OpenFile(rollout, os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.WriteString(codexSettings("luna", "low", "default") + "\n")
	_ = f.Close()
	if s := scan()["present"]; s.Speed != "standard" {
		t.Fatal("A changed rollout kept its cached tier", s)
	}
}

func TestCodexObserverShowsTheTurnWhileRunningAndTheThreadBetweenTurns(t *testing.T) {
	root := t.TempDir()
	source := sourceFor(root, "Codex")
	path := filepath.Join(root, "sessions", "rollout.jsonl")
	write(t, path, strings.Join([]string{`{"type":"session_meta","payload":{"id":"one"}}`, codexSettings("sol", "xhigh", "ultrafast"), codexStarted, codexTurnContext("sol", "xhigh"), codexOutput}, "\n")+"\n")
	db := makeDB(t, filepath.Join(root, "state_5.sqlite"), `CREATE TABLE threads(id,title,cwd,updated_at,rollout_path,source,archived,model,reasoning_effort);
INSERT INTO threads VALUES('one','One','/tmp',1,'`+path+`','cli',0,'luna','low');`)
	_ = db.Close()
	info, _ := os.Stat(path)
	stat := info.Sys().(*syscall.Stat_t)
	writers := []rolloutWriter{{SourceID: source.ID, Path: path, PID: 1, Device: uint64(stat.Dev), Inode: uint64(stat.Ino)}}
	observer := newCodexObserver([]Source{source})
	live := func() LiveState {
		result := observer.snapshot(context.Background(), writers, nil, "")
		if len(result.Activity) != 1 || len(result.Sessions) != 1 {
			t.Fatal(result)
		}
		if a, s := result.Activity[0], result.Sessions[0]; a.Model != s.Model || a.Effort != s.Effort || a.Speed != s.Speed {
			t.Fatal(a, s)
		}
		return result.Activity[0]
	}
	if value := live(); value.State != "running" || value.Model != "sol" || value.Effort != "xhigh" || value.Speed != "ultrafast" {
		t.Fatal("A running turn showed the next turn's settings", value)
	}
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.WriteString(codexComplete + "\n" + codexSettings("luna", "low", "priority") + "\n")
	_ = f.Close()
	if value := live(); value.State != "idle" || value.Model != "luna" || value.Effort != "low" || value.Speed != "fast" {
		t.Fatal("An idle session showed its last turn, not its next", value)
	}
}

func TestSettingsReadsKeepEarlierValuesWhenEmpty(t *testing.T) {
	s := Session{Model: "sol", Effort: "xhigh", Speed: "fast", Ultracode: true}
	runtimeSettings{}.apply(&s)
	if s != (Session{Model: "sol", Effort: "xhigh", Speed: "fast", Ultracode: true}) {
		t.Fatal("An empty read wiped known settings", s)
	}
	runtimeSettings{Speed: "standard"}.apply(&s)
	if s.Effort != "xhigh" || !s.Ultracode || s.Speed != "standard" {
		t.Fatal(s)
	}
	runtimeSettings{Effort: "max"}.apply(&s)
	if s.Effort != "max" || s.Ultracode {
		t.Fatal("An effort read did not settle ultracode", s)
	}
	runtimeSettings{Ultracode: true}.apply(&s)
	if !s.Ultracode || s.Effort != "max" {
		t.Fatal(s)
	}
	for _, value := range []any{Session{Ultracode: true}, LiveState{Ultracode: true}} {
		data, _ := json.Marshal(value)
		if !strings.Contains(string(data), `"ultracode":true`) {
			t.Fatal(string(data))
		}
	}
	if data, _ := json.Marshal(Session{}); strings.Contains(string(data), "ultracode") {
		t.Fatal(string(data))
	}
}

func claudeReply(fields string) string {
	return `{"type":"assistant",` + fields + `"message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"placeholder"}],"usage":{"speed":"standard"}}}`
}
func claudeMarker(kind string, sidechain bool) string {
	return fmt.Sprintf(`{"type":"attachment","isSidechain":%t,"attachment":{"type":"%s","reminderType":"full"}}`, sidechain, kind)
}

var claudePadding = strings.Repeat(`{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","content":"`+strings.Repeat("z", 1000)+`"}]}}`+"\n", 1200)

func TestClaudeEffortPrefersPerTurnEffort(t *testing.T) {
	path := filepath.Join(t.TempDir(), "claude.jsonl")
	for _, test := range []struct{ records, effort string }{
		{claudeReply(`"effort":"xhigh","perTurnEffort":"max",`), "max"},
		{claudeReply(`"perTurnEffort":"high",`), "high"},
		{claudeReply(`"effort":"xhigh","perTurnEffort":null,`), "xhigh"},
		{claudeReply(`"effort":"low","perTurnEffort":"",`), "low"},
		{claudeReply(`"perTurnEffort":"max",`) + "\n" + claudePadding + claudeReply(``), "max"},
	} {
		write(t, path, test.records+"\n")
		if actual := claudeTranscriptSettings(context.Background(), path, true); actual.Effort != test.effort || actual.Model != "claude-opus-5-5" {
			t.Fatal(test.records[:60], actual)
		}
	}
	// History labels each reply the same way.
	var reply map[string]any
	if err := json.Unmarshal([]byte(claudeReply(`"effort":"high","perTurnEffort":"max",`)), &reply); err != nil || claudeMessageSettings(reply).Effort != "max" {
		t.Fatal(reply, err)
	}
	write(t, path, claudeReply(`"effort":"high",`)+"\n"+strings.Replace(claudeReply(`"effort":"max",`), `"usage":{"speed":"standard"}`, `"usage":{"speed":"fast"}`, 1)+"\n")
	if actual := claudeTranscriptSettings(context.Background(), path, true); actual.Speed != "fast" || actual.Effort != "max" {
		t.Fatal(actual)
	}
}

func TestClaudeUltracodeFollowsTheNewestMarker(t *testing.T) {
	path := filepath.Join(t.TempDir(), "claude.jsonl")
	on := claudeMarker("ultra_effort_enter", false) + "\n" + claudePadding + claudeReply(`"effort":"xhigh",`) + "\n"
	write(t, path, on)
	if actual := claudeTranscriptSettings(context.Background(), path, true); !actual.Ultracode || actual.Effort != "xhigh" {
		t.Fatal(actual)
	}
	if claudeTranscriptSettings(context.Background(), path, false).Ultracode {
		t.Fatal("Markers were read when Desktop settings decide ultracode")
	}
	off := on + claudeMarker("ultra_effort_exit", false) + "\n" + claudeReply(`"effort":"xhigh",`) + "\n"
	write(t, path, off)
	if claudeTranscriptSettings(context.Background(), path, true).Ultracode {
		t.Fatal("An exit marker left ultracode on")
	}
	// Subagent markers and per-turn keywords do not change the session.
	for _, kind := range []string{"workflow_keyword_request", "ultrathink_effort"} {
		off += claudeMarker(kind, false) + "\n"
	}
	write(t, path, off+claudeMarker("ultra_effort_enter", true)+"\n"+claudeReply(`"effort":"xhigh",`)+"\n")
	if claudeTranscriptSettings(context.Background(), path, true).Ultracode {
		t.Fatal("A sidechain marker or keyword turned ultracode on")
	}
	s := Session{Model: "claude-opus-4-6", Effort: "max", Ultracode: true}
	claudeDesktopSettings(&s, nil)
	if s.Ultracode {
		t.Fatal("Ultracode shown for a model without xhigh")
	}
	s = Session{Model: "claude-opus-5-5[1m]", Effort: "xhigh", Ultracode: true}
	claudeDesktopSettings(&s, nil)
	if !s.Ultracode {
		t.Fatal("Ultracode hidden for the 1M variant")
	}
}

func TestClaudeDesktopSettingsComeBeforeTheTranscript(t *testing.T) {
	a := fixture(t)
	root := filepath.Join(a.Config.Home, ".claude")
	desktop := filepath.Join(a.Config.Home, "Library/Application Support/Claude/claude-code-sessions/a/b")
	user := `{"type":"user","sessionId":"%s","cwd":"/tmp","message":{"content":"Placeholder"}}` + "\n"
	// A later reply that ran at the CLI default does not change Desktop's xhigh.
	write(t, filepath.Join(root, "projects/p/desk.jsonl"), fmt.Sprintf(user, "desk")+claudeReply(`"effort":"xhigh",`)+"\n"+claudeReply(`"effort":"medium",`)+"\n")
	write(t, filepath.Join(desktop, "local_desk.json"), `{"cliSessionId":"desk","lastActivityAt":1,"model":"claude-opus-5-5","effort":"xhigh","sessionSettings":{"ultracode":true}}`)
	write(t, filepath.Join(root, "projects/p/off.jsonl"), fmt.Sprintf(user, "off")+claudeMarker("ultra_effort_enter", false)+"\n"+claudeReply(`"effort":"xhigh",`)+"\n")
	write(t, filepath.Join(desktop, "local_off.json"), `{"cliSessionId":"off","lastActivityAt":1,"effort":"xhigh","sessionSettings":{"ultracode":false}}`)
	write(t, filepath.Join(root, "projects/p/cli.jsonl"), fmt.Sprintf(user, "cli")+claudeMarker("ultra_effort_enter", false)+"\n"+claudeReply(`"perTurnEffort":"xhigh",`)+"\n")
	scan := func() map[string]Session {
		result, err := a.Scan(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		sessions := map[string]Session{}
		for _, s := range result.Sessions {
			sessions[s.SessionID] = s
		}
		return sessions
	}
	// The second scan reads the cache.
	for range 2 {
		sessions := scan()
		if s := sessions["desk"]; s.Effort != "xhigh" || !s.Ultracode {
			t.Fatal(s)
		}
		if s := sessions["off"]; s.Effort != "xhigh" || s.Ultracode {
			t.Fatal("Desktop's off did not win over an older marker", s)
		}
		if s := sessions["cli"]; s.Effort != "xhigh" || !s.Ultracode {
			t.Fatal(s)
		}
	}
	// Without its Desktop record a session goes back to its markers.
	if err := os.Remove(filepath.Join(desktop, "local_off.json")); err != nil {
		t.Fatal(err)
	}
	if s := scan()["off"]; !s.Ultracode {
		t.Fatal("A cached read without markers was reused", s)
	}
}

func TestClaudeReplyKeepsTheSessionsEffortAndFast(t *testing.T) {
	a := fixture(t)
	root := filepath.Join(a.Config.Home, ".claude")
	fast := strings.Replace(claudeReply(`"effort":"xhigh",`), `"usage":{"speed":"standard"}`, `"usage":{"speed":"fast"}`, 1)
	write(t, filepath.Join(root, "projects/p/one.jsonl"), claudeMarker("ultra_effort_enter", false)+"\n"+fast+"\n")
	s := Session{Provider: "Claude", Root: root, SessionID: "one", Model: "claude-opus-5-5"}
	for _, test := range []struct{ model, effort, speed, wantEffort, wantSpeed string }{
		{"", "", "", "xhigh", "fast"},
		{"", "low", "standard", "low", "standard"},
		{"", "", "standard", "xhigh", "standard"},
		// A chosen model without the session's effort or Fast leaves them to Claude.
		{"claude-opus-4-6", "", "", "", ""},
		{"claude-haiku-5-5", "", "", "xhigh", ""},
	} {
		effort, speed := a.claudeResumeSettings(context.Background(), s, test.model, test.effort, test.speed)
		if effort != test.wantEffort || speed != test.wantSpeed {
			t.Fatal(test, effort, speed)
		}
		if _, err := runtimeCommand(s, test.model, effort, speed); err != nil {
			t.Fatal(test, err)
		}
	}
	write(t, filepath.Join(a.Config.Home, "Library/Application Support/Claude/claude-code-sessions/a/b/local_one.json"), `{"cliSessionId":"one","lastActivityAt":1,"effort":"max"}`)
	if effort, _ := a.claudeResumeSettings(context.Background(), s, "", "", ""); effort != "max" {
		t.Fatal("Desktop's effort did not win", effort)
	}
	s.SessionID = "missing"
	if effort, speed := a.claudeResumeSettings(context.Background(), s, "", "", ""); effort != "" || speed != "" {
		t.Fatal(effort, speed)
	}
}

func TestImportCacheFromAnOlderReaderIsReadAgain(t *testing.T) {
	a := fixture(t)
	root := filepath.Join(a.Config.Home, ".claude")
	path := filepath.Join(root, "projects/p/one.jsonl")
	write(t, path, `{"type":"user","sessionId":"one","cwd":"/tmp","message":{"content":"Placeholder"}}`+"\n"+claudeReply(`"perTurnEffort":"max",`)+"\n")
	path, _ = filepath.EvalSymlinks(path)
	signature, _ := fileSignature(path)
	stale := map[string]cacheEntry{path: {Signature: signature, Session: Session{ID: "stale", SessionID: "one", Provider: "Claude", Title: "Stale"}, Markers: true}}
	for _, test := range []struct {
		saved any
		read  bool
	}{
		{map[string]map[string]any{path: {"signature": signature, "session": stale[path].Session}}, true},
		{importCache{Version: importCacheVersion - 1, Claude: stale}, true},
		{importCache{Version: importCacheVersion, Claude: stale}, false},
	} {
		if err := saveJSON(filepath.Join(a.Config.Support, "import-cache.json"), test.saved); err != nil {
			t.Fatal(err)
		}
		result, err := a.Scan(context.Background())
		if err != nil || len(result.Sessions) != 1 || (result.Sessions[0].Effort == "max") != test.read || (result.Sessions[0].Title == "Stale") == test.read {
			t.Fatal(test.saved, result, err)
		}
		var cache importCache
		if err := readJSON(filepath.Join(a.Config.Support, "import-cache.json"), &cache); err != nil || cache.Version != importCacheVersion || len(cache.Claude) != 1 {
			t.Fatal(cache, err)
		}
	}
}
