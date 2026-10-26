package localcli

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestClaudeActivityUsesVerifiedLiveRowsAndKeepsChildHistory(t *testing.T) {
	a := providerFixture(t, "reply")
	root := filepath.Join(a.Config.Home, ".claude")
	path := filepath.Join(root, "projects/p/parent.jsonl")
	write(t, path, record("one", "Main response"))
	write(t, filepath.Join(root, "sessions/stale.json"), `{"sessionId":"stale","status":"busy","pid":1}`)
	write(t, filepath.Join(root, "projects/p/parent/subagents/agent-review.jsonl"), record("review", "Review response")+`{"type":"system","subtype":"stop_hook_summary"}`+"\n")
	source := sourceFor(root, "Claude")
	reply, _ := json.Marshal([]map[string]any{{"sessionId": "parent", "status": "busy", "name": "Live parent", "cwd": a.Config.Home, "pid": 123}})
	a.Config.Environment = append(a.Config.Environment, "CAMP_LOCAL_TEST_REPLY="+string(reply))
	result, err := a.Activity(context.Background(), ActivityRequest{Sources: []Source{source}})
	if err != nil || len(result.Activity) != 1 || len(result.Sessions) != 1 || len(result.Errors) != 0 {
		t.Fatal(result, err)
	}
	live := result.Activity[0]
	if live.State != "running" || live.Owner != "Claude Code" || live.PID != 123 || live.Model != "fixture-model" || len(live.Children) != 1 || live.Children[0].Status != "done" {
		t.Fatal(live)
	}
	if len(result.Models[source.ID]) != 15 || result.ObservedAt == 0 {
		t.Fatal(result)
	}
	if err := a.assertClaudeAvailable(context.Background(), result.Sessions[0]); err == nil || !strings.Contains(err.Error(), "open in Claude Code") {
		t.Fatal("External session was available for takeover", err)
	}
}

func TestActivityStatesAndIdleFocus(t *testing.T) {
	for _, state := range []struct{ native, expected string }{{"idle", "idle"}, {"waiting", "waiting"}, {"waiting_for_input", "waiting"}, {"future-state", "unknown"}} {
		t.Run(state.native, func(t *testing.T) {
			a := providerFixture(t, "reply")
			root := filepath.Join(a.Config.Home, ".claude")
			write(t, filepath.Join(root, "projects/p/parent.jsonl"), record("one", "Response"))
			write(t, filepath.Join(root, "projects/p/parent/subagents/agent-child.jsonl"), record("child", "Child"))
			write(t, filepath.Join(root, "sessions/registry.json"), `{}`)
			a.Config.Environment = append(a.Config.Environment, `CAMP_LOCAL_TEST_REPLY=[{"sessionId":"parent","status":"`+state.native+`"}]`)
			source := sourceFor(root, "Claude")
			result, err := a.Activity(context.Background(), ActivityRequest{Sources: []Source{source}, SelectedID: source.ID + ":parent"})
			if err != nil || len(result.Activity) != 1 || result.Activity[0].State != state.expected || len(result.Activity[0].Children) != 1 || result.Activity[0].Children[0].Status != "unknown" {
				t.Fatal(result, err)
			}
			if err := a.assertClaudeAvailable(context.Background(), result.Sessions[0]); err == nil {
				t.Fatal("Idle external ownership did not block resume")
			}
		})
	}
}

func TestActivityStaleRegistryAndErrorsDoNotInventRunningSessions(t *testing.T) {
	for _, reply := range []string{`[]`, `{}`, `not JSON`, `null`, `[1,null,{"sessionId":"../outside"}]`} {
		t.Run(reply, func(t *testing.T) {
			a := providerFixture(t, "reply")
			root := filepath.Join(a.Config.Home, ".claude")
			write(t, filepath.Join(root, "sessions/stale.json"), `{"sessionId":"parent","status":"busy","pid":1}`)
			write(t, filepath.Join(root, "projects/p/parent.jsonl"), record("one", "Response"))
			a.Config.Environment = append(a.Config.Environment, "CAMP_LOCAL_TEST_REPLY="+reply)
			result, err := a.Activity(context.Background(), ActivityRequest{Sources: []Source{sourceFor(root, "Claude")}})
			if err != nil || len(result.Activity) != 0 || len(result.Sessions) != 0 {
				t.Fatal(result, err)
			}
			if reply != `[]` && !strings.HasPrefix(reply, "[") && len(result.Errors) != 1 {
				t.Fatal("Invalid live status was silently accepted", result)
			}
		})
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := fixture(t).Activity(ctx, ActivityRequest{Sources: []Source{{Provider: "Claude"}}}); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}

func TestActivityFailureIsProfileScopedAndSafe(t *testing.T) {
	a := providerFixture(t, "failure")
	root := filepath.Join(a.Config.Home, ".claude")
	write(t, filepath.Join(root, "sessions/registry.json"), `{}`)
	source := sourceFor(root, "Claude")
	result, err := a.Activity(context.Background(), ActivityRequest{Sources: []Source{source, sourceFor(filepath.Join(a.Config.Home, ".codex"), "Codex")}})
	if err != nil || len(result.Errors) != 1 || result.Errors[source.ID] == "" || strings.Contains(result.Errors[source.ID], "private-provider") || len(result.Models) != 2 {
		t.Fatal(result, err)
	}
	for _, input := range []string{`[] {}`, `null`, `{}`, `{"sources":null}`} {
		if _, err := a.Run(context.Background(), "activity", strings.NewReader(input)); err == nil {
			t.Fatal("Invalid activity request accepted", input)
		}
	}
	for _, input := range []string{`[]`, `{"sources":[],"selectedID":"none"}`} {
		if _, err := a.Run(context.Background(), "activity", strings.NewReader(input)); err != nil {
			t.Fatal(input, err)
		}
	}
}

// activityLimits restores the poll limits and scan a test replaces.
func activityLimits(t *testing.T) {
	t.Helper()
	poll, read, scan, budget, children := claudeActivityTime, claudeChildReadTime, claudeChildScanTime, claudeChildReadBytes, activityChildren
	t.Cleanup(func() {
		claudeActivityTime, claudeChildReadTime, claudeChildScanTime, claudeChildReadBytes, activityChildren = poll, read, scan, budget, children
	})
}

func TestClaudeSlowChildScanKeepsEveryLiveState(t *testing.T) {
	activityLimits(t)
	claudeChildScanTime = 50 * time.Millisecond
	// One parent's subagent tree cannot be scanned within its deadline.
	activityChildren = func(ctx context.Context, s Session, busy bool, limit int, cache *childCache) ([]Child, error) {
		if s.SessionID != "busy" {
			return scanChildren(ctx, s, busy, limit, cache)
		}
		<-ctx.Done()
		return []Child{{ID: "listed", Status: "running"}}, ctx.Err()
	}
	a := providerFixture(t, "reply")
	root := filepath.Join(a.Config.Home, ".claude")
	for _, id := range []string{"quiet", "busy"} {
		write(t, filepath.Join(root, "projects/p/"+id+".jsonl"), record(id, "Response"))
	}
	write(t, filepath.Join(root, "sessions/1.json"), `{}`)
	a.Config.Environment = append(a.Config.Environment, `CAMP_LOCAL_TEST_REPLY=[{"sessionId":"busy","status":"busy","pid":2},{"sessionId":"quiet","status":"busy","pid":1}]`)
	result, err := a.Activity(context.Background(), ActivityRequest{Sources: []Source{sourceFor(root, "Claude")}})
	if err != nil || len(result.Errors) != 0 || len(result.Activity) != 2 {
		t.Fatal("a slow child scan failed the poll", result.Errors, err)
	}
	for _, live := range result.Activity {
		if live.State != "running" || live.Children == nil {
			t.Fatal(live)
		}
		if strings.HasSuffix(live.ID, ":busy") && (len(live.Children) != 1 || live.Children[0].ID != "listed") {
			t.Fatal("a scan past its deadline dropped the subagents it listed", live)
		}
	}
}

func TestClaudePollPastItsDeadlineKeepsWhatItObserved(t *testing.T) {
	activityLimits(t)
	claudeActivityTime, claudeChildScanTime = 2*time.Second, time.Minute
	// The first profile's subagent scan outlasts the whole poll.
	activityChildren = func(ctx context.Context, _ Session, _ bool, _ int, _ *childCache) ([]Child, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	a := providerFixture(t, "reply")
	first, second := filepath.Join(a.Config.Home, ".claude"), filepath.Join(a.Config.Home, ".claude-work")
	for _, root := range []string{first, second} {
		write(t, filepath.Join(root, "projects/p/parent.jsonl"), record("one", "Response"))
		write(t, filepath.Join(root, "sessions/1.json"), `{}`)
	}
	a.Config.Environment = append(a.Config.Environment, `CAMP_LOCAL_TEST_REPLY=[{"sessionId":"parent","status":"busy","pid":1}]`)
	sources := []Source{sourceFor(first, "Claude"), sourceFor(second, "Claude"), sourceFor(filepath.Join(a.Config.Home, ".codex"), "Codex")}
	result, err := a.Activity(context.Background(), ActivityRequest{Sources: sources})
	if err != nil || len(result.Activity) != 1 || result.Activity[0].SourceID != sources[0].ID || result.Activity[0].State != "running" || result.Activity[0].Children == nil {
		t.Fatal("the poll dropped what it observed", result, err)
	}
	if len(result.Errors) != 1 || result.Errors[sources[1].ID] != "Live status timed out" || len(result.Models) != 3 {
		t.Fatal("only the profile the poll could not reach reports an error", result.Errors, len(result.Models))
	}
}

func TestClaudePollsReuseSubagentFactsUntilTheFileChanges(t *testing.T) {
	a := providerFixture(t, "reply")
	root := filepath.Join(a.Config.Home, ".claude")
	write(t, filepath.Join(root, "projects/p/parent.jsonl"), record("one", "Response"))
	write(t, filepath.Join(root, "sessions/1.json"), `{}`)
	child := filepath.Join(root, "projects/p/parent/subagents/agent-review.jsonl")
	model := func(name string) string {
		data, _ := json.Marshal(map[string]any{"type": "assistant", "message": map[string]any{"model": name}})
		return string(data) + "\n"
	}
	write(t, child, model("model-one"))
	a.Config.Environment = append(a.Config.Environment, `CAMP_LOCAL_TEST_REPLY=[{"sessionId":"parent","status":"busy","pid":1}]`)
	poll := func() Child {
		t.Helper()
		result, err := a.Activity(context.Background(), ActivityRequest{Sources: []Source{sourceFor(root, "Claude")}})
		if err != nil || len(result.Activity) != 1 || len(result.Activity[0].Children) != 1 {
			t.Fatal(result, err)
		}
		return result.Activity[0].Children[0]
	}
	if poll().Model != "model-one" {
		t.Fatal("the first poll did not read the subagent")
	}
	// Same size and modification time. Each poll starts from the saved cache,
	// so only that cache can still report the old model.
	info, _ := os.Stat(child)
	write(t, child, model("model-two"))
	if err := os.Chtimes(child, info.ModTime(), info.ModTime()); err != nil {
		t.Fatal(err)
	}
	if poll().Model != "model-one" {
		t.Fatal("an unchanged subagent file was read again")
	}
	later := info.ModTime().Add(time.Second)
	if err := os.Chtimes(child, later, later); err != nil {
		t.Fatal(err)
	}
	if poll().Model != "model-two" {
		t.Fatal("a changed subagent file kept stale facts")
	}
	if info, err := os.Stat(filepath.Join(a.Config.Support, "activity-cache.json")); err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("the activity cache is not private", err)
	}
}
