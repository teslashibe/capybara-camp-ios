package localcli

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/google/uuid"
)

// ProfileUsage is what Camp knows about one profile's account before a turn:
// who is signed in, a stable account key (profiles on the same account share
// it) and the latest usage windows. No probe sends a model request, and no
// token is read or returned.
type ProfileUsage struct {
	Provider     string        `json:"provider"`
	Root         string        `json:"root"`
	SourceID     string        `json:"sourceID"`
	SignedIn     bool          `json:"signedIn"`
	Auth         string        `json:"auth"`
	AccountKey   *string       `json:"accountKey"`
	Email        *string       `json:"email"`
	Plan         *string       `json:"plan"`
	UsageAllowed *bool         `json:"usageAllowed"`
	Blocked      bool          `json:"blocked"`
	ResetsAt     *int64        `json:"resetsAt"`
	Windows      []usageWindow `json:"windows"`
	UsageSource  string        `json:"usageSource"`
	CheckedAt    int64         `json:"checkedAt"`
	Error        string        `json:"error,omitempty"`
}

type profileUsageRequest struct {
	Profiles []struct {
		Provider string `json:"provider"`
		Root     string `json:"root"`
	} `json:"profiles"`
}

func (a *App) profileUsage(ctx context.Context, input io.Reader) (any, error) {
	var request profileUsageRequest
	decoder := json.NewDecoder(io.LimitReader(input, 64<<10+1))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&request) != nil || decoder.Decode(new(any)) != io.EOF || len(request.Profiles) == 0 || len(request.Profiles) > 32 {
		return nil, errors.New("Invalid profile usage request")
	}
	sources, _, err := a.sources()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	results := make([]ProfileUsage, len(request.Profiles))
	for i, profile := range request.Profiles {
		if profile.Provider != "Codex" && profile.Provider != "Claude" || !filepath.IsAbs(profile.Root) {
			return nil, errors.New("Choose Codex or Claude profiles")
		}
		root, err := canonical(profile.Root, a.Config.Home)
		if err != nil {
			return nil, errors.New("Choose Codex or Claude profiles")
		}
		var found *Source
		for index := range sources {
			if sources[index].Root == root && sources[index].Provider == profile.Provider {
				found = &sources[index]
			}
		}
		results[i] = ProfileUsage{Provider: profile.Provider, Root: root, SourceID: profile.Provider + ":" + root, Auth: "none", Windows: []usageWindow{}, UsageSource: "none"}
		if found == nil {
			results[i].Error = "Camp doesn't know this profile"
		}
	}
	// A few probes at a time: each starts a provider CLI.
	limit := make(chan struct{}, 4)
	var wait sync.WaitGroup
	for i := range results {
		if results[i].Error != "" {
			continue
		}
		wait.Add(1)
		go func(result *ProfileUsage) {
			defer wait.Done()
			select {
			case limit <- struct{}{}:
			case <-ctx.Done():
				result.Error = "The usage check timed out"
				return
			}
			defer func() { <-limit }()
			if result.Provider == "Codex" {
				a.codexProfileUsage(ctx, result)
			} else {
				a.claudeProfileUsage(ctx, result)
			}
			result.CheckedAt = time.Now().Unix()
		}(&results[i])
	}
	wait.Wait()
	if err := ctx.Err(); err != nil && errors.Is(err, context.Canceled) {
		return nil, err
	}
	return map[string]any{"profiles": results}, nil
}

func optional(value string) *string {
	if value == "" || len(value) > 320 || strings.ContainsAny(value, "\r\n\x00") {
		return nil
	}
	return &value
}

// settle derives blocked and the reset Camp waits for from the windows: the
// latest reset among full session and weekly windows. When credits cover the
// work, neither full windows nor exhausted included usage block the account.
func (p *ProfileUsage) settle(now time.Time, covered bool) {
	var resets int64
	for _, w := range p.Windows {
		if !covered && w.Kind != "model" && w.UsedPercent >= 100 && w.ResetsAt > now.Unix() {
			p.Blocked = true
			resets = max(resets, w.ResetsAt)
		}
	}
	if !covered && p.UsageAllowed != nil && !*p.UsageAllowed {
		p.Blocked = true
	}
	if resets > 0 {
		p.ResetsAt = &resets
	}
}

// codexProfileUsage reads the account through the profile's own app-server:
// account/read without a token refresh, then the usage endpoint behind
// account/rateLimits/read. Neither is a model request.
func (a *App) codexProfileUsage(ctx context.Context, result *ProfileUsage) {
	if record, err := readProviderRecord(result.Root); err != nil || record != nil {
		// Model provider profiles use API keys and never take part.
		result.Auth = "provider"
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	session := Session{Provider: "Codex", Root: result.Root, CWD: result.Root}
	c, err := a.connect(ctx, session, []string{"codex", "app-server", "--stdio"}, false, nil)
	if err != nil {
		result.Error = "Codex couldn't start to check this account"
		return
	}
	defer c.Close()
	unavailable := "Codex couldn't read this account"
	if _, err = c.RPC("initialize", map[string]any{"clientInfo": map[string]any{"name": "capybara_usage", "version": campVersion}, "capabilities": map[string]any{"experimentalApi": true}}, 0); err != nil {
		result.Error = unavailable
		return
	}
	if err = c.Write(map[string]any{"method": "initialized", "params": map[string]any{}}); err != nil {
		result.Error = unavailable
		return
	}
	response, err := c.RPC("account/read", map[string]any{"refreshToken": false}, 15*time.Second)
	if err != nil {
		result.Error = unavailable
		return
	}
	account := object(response["account"])
	switch str(account["type"]) {
	case "":
		return
	case "chatgpt":
		result.SignedIn, result.Auth = true, "chatgpt"
	default:
		result.SignedIn, result.Auth = true, "apiKey"
		return
	}
	email, plan := str(account["email"]), str(account["planType"])
	result.Email, result.Plan = optional(email), optional(plan)
	limits, err := c.RPC("account/rateLimits/read", map[string]any{"excludeResetCreditDetails": true}, 15*time.Second)
	if err != nil {
		if email != "" {
			result.AccountKey = optional("codex-email:" + strings.ToLower(email))
		}
		result.Error = "Codex couldn't read this account's usage"
		return
	}
	if id := str(limits["accountId"]); identityPart(id) {
		result.AccountKey = optional("codex:" + id)
	} else if email != "" {
		result.AccountKey = optional("codex-email:" + strings.ToLower(email))
	}
	if allowed, ok := limits["ordinaryUsageAllowed"].(bool); ok {
		result.UsageAllowed = &allowed
	}
	buckets := map[string]map[string]any{}
	for id, value := range object(limits["rateLimitsByLimitId"]) {
		if snapshot := object(value); snapshot != nil && len(buckets) < 32 {
			buckets[id] = snapshot
		}
	}
	if snapshot := object(limits["rateLimits"]); snapshot != nil && buckets[codexBucket(snapshot)] == nil {
		buckets[codexBucket(snapshot)] = snapshot
	}
	if result.Plan == nil {
		result.Plan = optional(str(object(buckets["codex"])["planType"]))
	}
	windows, blocked := codexWindows(buckets)
	result.Windows, result.UsageSource = windows, "live"
	result.settle(time.Now(), codexCovered(buckets))
	result.Blocked = result.Blocked || blocked
}

type claudeAccount struct {
	OauthAccount *struct {
		AccountUUID      string `json:"accountUuid"`
		OrganizationUUID string `json:"organizationUuid"`
		EmailAddress     string `json:"emailAddress"`
	} `json:"oauthAccount"`
}

// claudeGlobalConfig is where Claude keeps the non-secret account descriptor:
// ~/.claude.json for the default profile (Camp leaves CLAUDE_CONFIG_DIR unset
// there) and .claude.json inside every other profile.
func (a *App) claudeGlobalConfig(root string) string {
	defaultRoot, _ := canonical(filepath.Join(a.Config.Home, ".claude"), a.Config.Home)
	if root == defaultRoot {
		return filepath.Join(a.Config.Home, ".claude.json")
	}
	return filepath.Join(root, ".claude.json")
}

func readClaudeAccount(path string) (claudeAccount, error) {
	var account claudeAccount
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return account, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || !ownedByUser(info) || info.Size() > 64<<20 {
		return account, errors.New("Claude's account file is unreadable")
	}
	err = json.NewDecoder(io.LimitReader(file, 64<<20)).Decode(&account)
	return account, err
}

// claudeProfileUsage reads identity from Claude's safe-mode auth status and the
// account descriptor, then usage from the get_usage control request on an
// idle stream-json process. Without that, it falls back to the last limit
// recorded in the profile's own transcripts.
func (a *App) claudeProfileUsage(ctx context.Context, result *ProfileUsage) {
	session := Session{Provider: "Claude", Root: result.Root, CWD: result.Root}
	out, _, err := a.probeExit(ctx, session, []string{"claude", "--safe-mode", "auth", "status", "--json"}, 15*time.Second, result.Root)
	var status map[string]any
	if err != nil || json.Unmarshal(out, &status) != nil || status == nil {
		result.Error = "Claude couldn't read this account"
		return
	}
	if status["loggedIn"] != true {
		return
	}
	result.SignedIn = true
	if str(status["authMethod"]) != "claude.ai" || str(status["apiProvider"]) != "firstParty" {
		result.Auth = "apiKey"
		return
	}
	result.Auth = "claude.ai"
	email, org := str(status["email"]), str(status["orgId"])
	result.Email, result.Plan = optional(email), optional(str(status["subscriptionType"]))
	if account, err := readClaudeAccount(a.claudeGlobalConfig(result.Root)); err == nil && account.OauthAccount != nil {
		descriptor := account.OauthAccount
		if identityPart(descriptor.AccountUUID) && identityPart(descriptor.OrganizationUUID) && (org == "" || org == descriptor.OrganizationUUID) && (email == "" || strings.EqualFold(email, descriptor.EmailAddress)) {
			result.AccountKey = optional("claude:" + descriptor.OrganizationUUID + ":" + descriptor.AccountUUID)
		}
	}
	if result.AccountKey == nil && identityPart(org) && email != "" {
		result.AccountKey = optional("claude-email:" + org + ":" + strings.ToLower(email))
	}
	if a.claudeUsage(ctx, result) {
		return
	}
	a.claudeLastLimit(ctx, result)
}

// claudeUsage asks an idle `claude -p` for get_usage. It never writes a user
// message, keeps no session and loads no user settings or hooks.
func (a *App) claudeUsage(ctx context.Context, result *ProfileUsage) bool {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	if err := os.MkdirAll(a.Config.Support, 0700); err != nil {
		return false
	}
	work, err := os.MkdirTemp(a.Config.Support, "camp-usage-")
	if err != nil {
		return false
	}
	defer os.RemoveAll(work)
	session := Session{Provider: "Claude", Root: result.Root, CWD: work}
	command := []string{"claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--tools", "", "--strict-mcp-config",
		"--safe-mode", "--no-session-persistence", "--setting-sources", "", "--disable-slash-commands"}
	c, err := a.connect(ctx, session, command, false, nil)
	if err != nil {
		return false
	}
	defer c.Close()
	id := uuid.NewString()
	if c.Write(map[string]any{"type": "control_request", "request_id": id, "request": map[string]any{"subtype": "get_usage", "skip_behaviors": true}}) != nil {
		return false
	}
	for {
		event, err := c.Next()
		if err != nil {
			return false
		}
		if event == nil || str(event["type"]) != "control_response" {
			continue
		}
		response := object(event["response"])
		if str(response["request_id"]) != id {
			continue
		}
		if str(response["subtype"]) != "success" {
			return false
		}
		usage := object(response["response"])
		if result.Plan == nil {
			result.Plan = optional(str(usage["subscription_type"]))
		}
		if usage["rate_limits_available"] != true {
			return false
		}
		result.Windows, result.UsageSource = claudeUsageWindows(object(usage["rate_limits"])), "live"
		result.settle(time.Now(), false)
		return true
	}
}

// claudeUsageWindows reads get_usage rate_limits. Unlike rate_limit_event,
// utilization is a percentage and resets_at an ISO 8601 time.
func claudeUsageWindows(limits map[string]any) []usageWindow {
	windows := []usageWindow{}
	add := func(kind, name string, minutes int64, window map[string]any) {
		used, ok := percent(window["utilization"])
		if !ok {
			return
		}
		w := usageWindow{Kind: kind, Name: name, UsedPercent: used, WindowMinutes: minutes}
		if at, err := time.Parse(time.RFC3339Nano, str(window["resets_at"])); err == nil {
			w.ResetsAt = at.Unix()
		}
		windows = append(windows, w)
	}
	for _, name := range []string{"five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"} {
		if window := object(limits[name]); window != nil {
			kind, label := claudeLimitKinds[name], ""
			if kind == "model" {
				label = name
			}
			add(kind, label, claudeWindowMinutes[name], window)
		}
	}
	for _, value := range array(limits["model_scoped"]) {
		window := object(value)
		if name := str(window["display_name"]); name != "" && len(name) <= 80 {
			add("model", name, 0, window)
		}
	}
	return windows
}

// claudeLastLimit finds the newest limit record in the profile's recent
// transcripts whose reset is still ahead. It reads saved records only to learn
// about this account, never to detect a new limit, and skips records a move
// brought in from another account.
func (a *App) claudeLastLimit(ctx context.Context, result *ProfileUsage) {
	type transcript struct {
		path    string
		updated time.Time
	}
	recent := []transcript{}
	projects, _ := os.ReadDir(filepath.Join(result.Root, "projects"))
	for _, project := range projects {
		if !project.IsDir() {
			continue
		}
		entries, _ := os.ReadDir(filepath.Join(result.Root, "projects", project.Name()))
		for _, entry := range entries {
			if info, err := entry.Info(); err == nil && info.Mode().IsRegular() && strings.HasSuffix(entry.Name(), ".jsonl") {
				recent = append(recent, transcript{filepath.Join(result.Root, "projects", project.Name(), entry.Name()), info.ModTime()})
			}
		}
		if len(recent) > 20000 {
			break
		}
	}
	sort.Slice(recent, func(i, j int) bool { return recent[i].updated.After(recent[j].updated) })
	now := time.Now().Unix()
	var newest, resets int64
	kind := ""
	for index, file := range recent {
		if index == 20 || ctx.Err() != nil {
			break
		}
		arrived := a.movedCopyTime("Claude:" + result.Root + ":" + strings.TrimSuffix(filepath.Base(file.path), ".jsonl"))
		_ = tailLines(ctx, file.path, 256<<10, func(_ int, d map[string]any) error {
			if d["isApiErrorMessage"] != true || str(d["apiError"]) != "usage_limit_reached" || d["isSidechain"] == true {
				return nil
			}
			info := object(object(d["apiErrorParams"])["rate_limit_info"])
			at, _ := integer(info["resetsAt"])
			written, err := time.Parse(time.RFC3339Nano, str(d["timestamp"]))
			if at <= now || err != nil || written.Unix() < newest || written.Unix() <= arrived {
				return nil
			}
			newest, resets, kind = written.Unix(), at, claudeLimitKinds[str(info["rateLimitType"])]
			return nil
		})
	}
	if resets == 0 {
		return
	}
	if kind == "" || kind == "credits" {
		kind = "unknown"
	}
	result.Blocked, result.ResetsAt, result.UsageSource = true, &resets, "transcript"
	result.Windows = []usageWindow{{Kind: kind, UsedPercent: 100, ResetsAt: resets}}
}
