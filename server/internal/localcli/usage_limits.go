package localcli

import (
	"encoding/json"
	"math"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// Usage limits are normalized here and reported as two conversation events:
// "limit" when a subscription limit ended the turn, and "usage" with windows
// whenever the provider reports its rate-limit meter. The helper only detects;
// the app chooses another account. Only structured error channels count, never
// agent output or saved history, because a model can say the same words.

const limitMessageLimit = 1024

// limitNow is the clock the drivers judge resets against; tests pin it to the
// lab capture time.
var limitNow = time.Now

// limitEvent builds the "limit" event. resetsAt is epoch seconds, or 0 when
// the provider gave no reset (credits, quota and plan limits).
func limitEvent(provider, kind string, resetsAt int64, message, source string) map[string]any {
	if len(message) > limitMessageLimit {
		cut := limitMessageLimit
		for cut > 0 && !utf8.RuneStart(message[cut]) {
			cut--
		}
		message = message[:cut]
	}
	event := map[string]any{"type": "limit", "provider": provider, "kind": kind, "resetsAt": nil, "message": message, "source": source}
	if resetsAt > 0 {
		event["resetsAt"] = resetsAt
	}
	return event
}

// usageWindow is one meter window. usedPercent is 0 to 100 (it can pass 100).
type usageWindow struct {
	Kind          string  `json:"kind"`
	Name          string  `json:"name,omitempty"`
	UsedPercent   float64 `json:"usedPercent"`
	WindowMinutes int64   `json:"windowMinutes,omitempty"`
	ResetsAt      int64   `json:"resetsAt,omitempty"`
}

func usageEvent(provider string, windows []usageWindow, blocked, warning bool) map[string]any {
	list := make([]any, 0, len(windows))
	for _, w := range windows {
		item := map[string]any{"kind": w.Kind, "usedPercent": w.UsedPercent}
		if w.Name != "" {
			item["name"] = w.Name
		}
		if w.WindowMinutes > 0 {
			item["windowMinutes"] = w.WindowMinutes
		}
		if w.ResetsAt > 0 {
			item["resetsAt"] = w.ResetsAt
		}
		list = append(list, item)
	}
	return map[string]any{"type": "usage", "provider": provider, "windows": list, "blocked": blocked, "warning": warning}
}

// Windows are classified by length, never by their primary or secondary slot:
// one plan reports its weekly window as primary with no secondary.
func windowKind(minutes int64) string {
	switch {
	case minutes <= 0:
		return "unknown"
	case minutes <= 1440:
		return "session"
	}
	return "weekly"
}

func integer(value any) (int64, bool) {
	switch v := value.(type) {
	case json.Number:
		if n, err := v.Int64(); err == nil {
			return n, true
		}
		if f, err := v.Float64(); err == nil {
			return int64(f), true
		}
	case float64:
		return int64(v), true
	case int64:
		return v, true
	case int:
		return int64(v), true
	}
	return 0, false
}

func percent(value any) (float64, bool) {
	switch v := value.(type) {
	case json.Number:
		f, err := v.Float64()
		return f, err == nil
	case float64:
		return v, true
	case int64:
		return float64(v), true
	case int:
		return float64(v), true
	}
	return 0, false
}

// codexLimits keeps the merged account/rateLimits snapshots of one turn, by
// limit bucket. Updates are sparse: a missing or null field keeps its value.
type codexLimits struct {
	buckets  map[string]map[string]any
	reported bool
}

func codexBucket(snapshot map[string]any) string {
	if id := str(snapshot["limitId"]); id != "" {
		return id
	}
	return "codex"
}

func (c *codexLimits) update(params map[string]any) map[string]any {
	snapshot := object(params["rateLimits"])
	if snapshot == nil {
		return nil
	}
	if c.buckets == nil {
		c.buckets = map[string]map[string]any{}
	}
	if len(c.buckets) >= 32 && c.buckets[codexBucket(snapshot)] == nil {
		return nil
	}
	merged := c.buckets[codexBucket(snapshot)]
	if merged == nil {
		merged = map[string]any{}
		c.buckets[codexBucket(snapshot)] = merged
	}
	for key, value := range snapshot {
		if value != nil {
			merged[key] = value
		}
	}
	windows, blocked := codexWindows(c.buckets)
	if len(windows) == 0 {
		// Provider profiles report null windows: unknown, not 0%.
		return nil
	}
	return usageEvent("Codex", windows, blocked, false)
}

// codexCovered is true when credits keep the account working past its plan
// windows: the snapshot's credits are unlimited or have a balance.
func codexCovered(buckets map[string]map[string]any) bool {
	for id, snapshot := range buckets {
		credits := object(snapshot["credits"])
		if id != "codex" && id != "gpt-reserve" || credits == nil {
			continue
		}
		if credits["hasCredits"] == true || credits["unlimited"] == true {
			return true
		}
	}
	return false
}

// codexWindows reads app-server RateLimitSnapshot objects (camelCase).
// Buckets other than "codex" are model-specific limits. A full window does
// not block an account whose credits cover the work; spent workspace credits
// always do.
func codexWindows(buckets map[string]map[string]any) ([]usageWindow, bool) {
	windows, blocked, covered := []usageWindow{}, false, codexCovered(buckets)
	ids := make([]string, 0, len(buckets))
	for id := range buckets {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	for _, id := range ids {
		snapshot := buckets[id]
		model := id != "codex" && id != "gpt-reserve"
		name := str(snapshot["limitName"])
		for _, slot := range []string{"primary", "secondary"} {
			window := object(snapshot[slot])
			used, ok := percent(window["usedPercent"])
			if !ok {
				continue
			}
			minutes, _ := integer(window["windowDurationMins"])
			resets, _ := integer(window["resetsAt"])
			w := usageWindow{Kind: windowKind(minutes), UsedPercent: used, WindowMinutes: minutes, ResetsAt: resets}
			if model {
				w.Kind, w.Name = "model", name
				if w.Name == "" {
					w.Name = id
				}
			}
			windows = append(windows, w)
			blocked = blocked || !model && !covered && used >= 100
		}
		reached := str(snapshot["rateLimitReachedType"])
		blocked = blocked || !model && reached != "" && (!covered || strings.HasPrefix(reached, "workspace_"))
	}
	return windows, blocked
}

// failure classifies an error from the error notification or a failed
// turn/completed. Only codexErrorInfo "usageLimitExceeded" is a limit: plain
// 429 throttles (responseTooManyFailedAttempts) and rateLimitExceeded are
// transient and keep Codex's own retries.
func (c *codexLimits) failure(failure map[string]any, source string, now time.Time) map[string]any {
	if c.reported || str(failure["codexErrorInfo"]) != "usageLimitExceeded" {
		return nil
	}
	c.reported = true
	message := str(failure["message"])
	kind, resets := "", int64(0)
	reached := str(object(c.buckets["codex"])["rateLimitReachedType"])
	switch {
	case strings.Contains(message, "Quota exceeded. Check your plan and billing details."):
		kind = "quota"
	case strings.Contains(message, "To use Codex with your ChatGPT plan"):
		kind = "plan"
	case strings.HasPrefix(reached, "workspace_") || strings.Contains(message, "out of credits") || strings.Contains(message, "spend cap"):
		kind = "credits"
	}
	if kind == "" {
		// The latest full window gives the reset; when several are full, the
		// account is blocked until the last of them resets.
		modelLimit := strings.Contains(message, "usage limit for ")
		windows, _ := codexWindows(c.buckets)
		for _, w := range windows {
			if w.UsedPercent < 100 || w.ResetsAt <= now.Unix() || (w.Kind == "model") != modelLimit {
				continue
			}
			if w.ResetsAt > resets {
				kind, resets = w.Kind, w.ResetsAt
			}
		}
		if kind == "unknown" {
			kind = "session"
		}
		if kind == "" && modelLimit {
			kind = "model"
		}
	}
	if kind == "" || kind == "model" && resets == 0 {
		if at, ok := parseCodexReset(message, now, time.Local); ok {
			resets = at
			if kind == "" {
				kind = "session"
				if time.Unix(at, 0).Sub(now) > 6*time.Hour {
					kind = "weekly"
				}
			}
		}
	}
	if kind == "" {
		kind = "unknown"
	}
	return limitEvent("Codex", kind, resets, message, source)
}

var (
	codexResetText  = regexp.MustCompile(`[Tt]ry again at (.+?)\.\s*$`)
	codexResetToday = regexp.MustCompile(`^(1[0-2]|[1-9]):([0-5]\d) (AM|PM)$`)
	codexResetDated = regexp.MustCompile(`^(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) (\d{1,2})(?:st|nd|rd|th), (\d{4}) (1[0-2]|[1-9]):([0-5]\d) (AM|PM)$`)
	months          = map[string]time.Month{"Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6, "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12}
)

func clock(hour, minute, meridiem string) (int, int) {
	h, _ := strconv.Atoi(hour)
	m, _ := strconv.Atoi(minute)
	if strings.EqualFold(meridiem, "pm") && h != 12 {
		h += 12
	}
	if strings.EqualFold(meridiem, "am") && h == 12 {
		h = 0
	}
	return h, m
}

// parseCodexReset reads "try again at 7:53 PM." or "try again at Oct 28th,
// 2026 5:53 PM." Codex formats the time in its own local zone without naming
// it; the helper runs on the same Mac, so location is time.Local there.
func parseCodexReset(message string, now time.Time, location *time.Location) (int64, bool) {
	match := codexResetText.FindStringSubmatch(message)
	if match == nil {
		return 0, false
	}
	now = now.In(location)
	if parts := codexResetToday.FindStringSubmatch(match[1]); parts != nil {
		h, m := clock(parts[1], parts[2], parts[3])
		at := time.Date(now.Year(), now.Month(), now.Day(), h, m, 0, 0, location)
		if at.Before(now.Add(-time.Minute)) {
			at = at.AddDate(0, 0, 1)
		}
		return at.Unix(), true
	}
	if parts := codexResetDated.FindStringSubmatch(match[1]); parts != nil {
		day, _ := strconv.Atoi(parts[2])
		year, _ := strconv.Atoi(parts[3])
		h, m := clock(parts[4], parts[5], parts[6])
		return time.Date(year, months[parts[1]], day, h, m, 0, 0, location).Unix(), true
	}
	return 0, false
}

// Claude's own blocking-limit prefixes (2.1.306). Warnings ("You've used",
// "You're close to") and switch notices never block.
var claudeLimitPrefixes = []string{"You've hit your", "You've reached your", "You're out of usage credits", "Your org is out of usage · add funds to continue",
	"Your org is out of usage · contact your admin", "Your seat type doesn't include usage credits", "Your seat type doesn't include usage",
	"Your usage allocation has been disabled by your admin", "Your group's usage limit is set to $0", "Fable 5 requires usage credits",
	"You're out of extra usage", "Your seat type doesn't include extra usage"}

var claudeCreditsText = regexp.MustCompile(`^(?:Fable|Haiku|Mythos|Opus|Sonnet)(?: [^·\n]{1,40})? requires usage credits\.`)

func claudeLimitText(text string) bool {
	for _, prefix := range claudeLimitPrefixes {
		if strings.HasPrefix(text, prefix) {
			return true
		}
	}
	return claudeCreditsText.MatchString(text)
}

var claudeLimitKinds = map[string]string{"five_hour": "session", "seven_day": "weekly", "seven_day_opus": "model", "seven_day_sonnet": "model", "seven_day_overage_included": "model", "overage": "credits"}

func claudeTextKind(text string) string {
	switch {
	case strings.Contains(text, "session limit"):
		return "session"
	case strings.Contains(text, "weekly limit"):
		return "weekly"
	case strings.Contains(text, "Opus limit") || strings.Contains(text, "Sonnet limit") || strings.Contains(text, "Fable limit"):
		return "model"
	case strings.Contains(text, "usage credit") || strings.Contains(text, "extra usage") || strings.Contains(text, "requires usage credits"):
		return "credits"
	case strings.HasPrefix(text, "Your "):
		return "plan"
	}
	return "unknown"
}

// claudeLimit reads a top-level synthetic error frame or a failed result.
// Both carry api_error "usage_limit_reached" and the reset in
// api_error_params.rate_limit_info. Subagent frames are only a hint and are
// never passed here.
func claudeLimit(event map[string]any, text, source string, now time.Time) map[string]any {
	if str(event["api_error"]) != "usage_limit_reached" {
		return nil
	}
	info := object(object(event["api_error_params"])["rate_limit_info"])
	kind := claudeLimitKinds[str(info["rateLimitType"])]
	resets, _ := integer(info["resetsAt"])
	if kind == "credits" {
		if at, ok := integer(info["overageResetsAt"]); ok {
			resets = at
		}
	}
	if kind == "" {
		kind = claudeTextKind(text)
	}
	if resets <= 0 {
		resets, _ = parseClaudeReset(text, now)
	}
	return limitEvent("Claude", kind, resets, text, source)
}

// claudeTextLimit covers CLIs without api_error: a synthetic 429 with one of
// Claude's own limit texts. API-key 429s ("API Error: Request rejected") and
// throttles never match.
func claudeTextLimit(result map[string]any, synthetic bool, now time.Time) map[string]any {
	text := str(result["result"])
	status, _ := integer(result["api_error_status"])
	if !synthetic || result["is_error"] != true || status != 429 || str(result["api_error"]) != "" || !claudeLimitText(text) {
		return nil
	}
	resets, _ := parseClaudeReset(text, now)
	return limitEvent("Claude", claudeTextKind(text), resets, text, "result")
}

var (
	claudeResetText  = regexp.MustCompile(`· resets (.+?) \(([A-Za-z_]+(?:/[A-Za-z0-9_+\-]+)*)\)(?: · progress saved)?$`)
	claudeResetToday = regexp.MustCompile(`^(1[0-2]|[1-9])(?::([0-5]\d))?(am|pm)$`)
	claudeResetDated = regexp.MustCompile(`^(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) (\d{1,2})(?:, (\d{4}))?(?: at|,) (1[0-2]|[1-9])(?::([0-5]\d))?(am|pm)$`)
)

// parseClaudeReset reads "· resets 1:40pm (America/Los_Angeles)" or
// "· resets Oct 24 at 11pm (America/Los_Angeles)", in the named zone.
func parseClaudeReset(text string, now time.Time) (int64, bool) {
	match := claudeResetText.FindStringSubmatch(strings.TrimSpace(text))
	if match == nil {
		return 0, false
	}
	location, err := time.LoadLocation(match[2])
	if err != nil {
		return 0, false
	}
	now = now.In(location)
	if parts := claudeResetToday.FindStringSubmatch(match[1]); parts != nil {
		minute := parts[2]
		if minute == "" {
			minute = "0"
		}
		h, m := clock(parts[1], minute, parts[3])
		at := time.Date(now.Year(), now.Month(), now.Day(), h, m, 0, 0, location)
		if at.Before(now) {
			at = at.AddDate(0, 0, 1)
		}
		return at.Unix(), true
	}
	if parts := claudeResetDated.FindStringSubmatch(match[1]); parts != nil {
		day, _ := strconv.Atoi(parts[2])
		year := now.Year()
		if parts[3] != "" {
			year, _ = strconv.Atoi(parts[3])
		}
		minute := parts[5]
		if minute == "" {
			minute = "0"
		}
		h, m := clock(parts[4], minute, parts[6])
		at := time.Date(year, months[parts[1]], day, h, m, 0, 0, location)
		if parts[3] == "" && at.Before(now.AddDate(0, 0, -1)) {
			at = at.AddDate(1, 0, 0)
		}
		return at.Unix(), true
	}
	return 0, false
}

var claudeWindowMinutes = map[string]int64{"five_hour": 300, "seven_day": 10080, "seven_day_opus": 10080, "seven_day_sonnet": 10080, "seven_day_overage_included": 10080}

// claudeUsage turns a rate_limit_event into the usage meter. utilization is a
// fraction here. Rejected while paid overage is in use is not blocked: the
// work continues on credits. Nor is a rejection by one model's own window:
// other models still run on the account.
func claudeUsage(event map[string]any) map[string]any {
	info := object(event["rate_limit_info"])
	if info == nil {
		return nil
	}
	windows := []usageWindow{}
	add := func(name string, utilization any, resetsAt any) {
		used, ok := percent(utilization)
		if !ok {
			return
		}
		kind := claudeLimitKinds[name]
		if kind == "" || kind == "credits" {
			return
		}
		resets, _ := integer(resetsAt)
		w := usageWindow{Kind: kind, UsedPercent: math.Round(used*10000) / 100, WindowMinutes: claudeWindowMinutes[name], ResetsAt: resets}
		if kind == "model" {
			w.Name = name
		}
		windows = append(windows, w)
	}
	unified := object(info["unifiedWindows"])
	names := make([]string, 0, len(unified))
	for name := range unified {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		window := object(unified[name])
		add(name, window["utilization"], window["resetsAt"])
	}
	if len(windows) == 0 {
		add(str(info["rateLimitType"]), info["utilization"], info["resetsAt"])
	}
	status := str(info["status"])
	blocked := status == "rejected" && info["isUsingOverage"] != true && claudeLimitKinds[str(info["rateLimitType"])] != "model"
	if len(windows) == 0 && status == "" {
		return nil
	}
	return usageEvent("Claude", windows, blocked, status == "allowed_warning")
}
