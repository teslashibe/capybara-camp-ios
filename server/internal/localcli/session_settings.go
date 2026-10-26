package localcli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"hash/fnv"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

// These are provider-reported values, never profile defaults or Camp's next-turn
// selections. Empty values mean the provider did not report the setting.
type runtimeSettings struct {
	Model     string `json:"model,omitempty"`
	Effort    string `json:"effort,omitempty"`
	Speed     string `json:"speed,omitempty"`
	Ultracode bool   `json:"ultracode,omitempty"`
}

func observedEffort(value any) string {
	switch s := str(value); s {
	case "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra":
		return s
	}
	return ""
}
func observedSpeed(value any) string {
	switch s := str(value); s {
	case "default", "standard":
		return "standard"
	case "priority", "fast":
		return "fast"
	case "ultrafast":
		return "ultrafast"
	}
	return ""
}
func observedModel(value any) string {
	s := str(value)
	if len(s) > 160 || s == "<synthetic>" || strings.ContainsAny(s, "\r\n\x00") {
		return ""
	}
	return s
}

// A short or failed read reports nothing, so it never wipes a value an earlier
// read found. Ultracode belongs to the effort it modifies: an effort read
// settles it, and on its own it can only turn it on.
func (s runtimeSettings) apply(session *Session) {
	if s.Model != "" {
		session.Model = s.Model
	}
	if s.Effort != "" || s.Ultracode {
		session.Ultracode = s.Ultracode
	}
	if s.Effort != "" {
		session.Effort = s.Effort
	}
	if s.Speed != "" {
		session.Speed = s.Speed
	}
}
func emitSettings(emit func(map[string]any) error, s runtimeSettings) error {
	return emit(map[string]any{"type": "settings", "model": s.Model, "effort": s.Effort, "speed": s.Speed})
}

// settingsReader follows a Codex rollout forwards. current is the running
// turn; thread is the newest settings event, which an idle session uses next.
type settingsReader struct {
	current, next, thread runtimeSettings
	// The previous record was a turn_context.
	turnStarted bool
}

// Claude Code sends perTurnEffort when it has one and the request's effort
// otherwise; a null or empty perTurnEffort counts as missing.
func claudeMessageSettings(d map[string]any) runtimeSettings {
	message := object(d["message"])
	speed := observedSpeed(object(message["usage"])["speed"])
	if speed == "" {
		speed = observedSpeed(d["speed"])
	}
	effort := observedEffort(d["perTurnEffort"])
	if effort == "" {
		effort = observedEffort(d["effort"])
	}
	return runtimeSettings{Model: observedModel(message["model"]), Effort: effort, Speed: speed}
}
func claudeMainChain(d map[string]any) bool {
	return !boolean(d["isSidechain"]) && (d["parent_tool_use_id"] == nil || d["parent_tool_use_id"] == "")
}
func codexThreadSettings(d map[string]any) (runtimeSettings, bool) {
	settings := object(object(d["payload"])["thread_settings"])
	if str(d["type"]) != "event_msg" || len(settings) == 0 {
		return runtimeSettings{}, false
	}
	return runtimeSettings{Model: observedModel(settings["model"]), Effort: observedEffort(settings["reasoning_effort"]), Speed: observedSpeed(settings["service_tier"])}, true
}

func (r *settingsReader) consume(d map[string]any) {
	turnStarted := r.turnStarted
	r.turnStarted = false
	if settings, ok := codexThreadSettings(d); ok {
		// Settings updates usually target the NEXT turn and arrive before it
		// starts. A turn with no tier from those takes the event written right
		// after its turn_context, with no record between.
		if turnStarted && r.current.Speed == "" {
			r.current.Speed = settings.Speed
		}
		r.next, r.thread = settings, settings
		return
	}
	if str(d["type"]) == "turn_context" {
		p := object(d["payload"])
		r.current = runtimeSettings{Model: observedModel(p["model"]), Effort: observedEffort(p["effort"]), Speed: r.next.Speed}
		if value, ok := p["service_tier"]; ok {
			r.current.Speed = observedSpeed(value)
		}
		r.turnStarted = true
	}
}

// other marks a record that carries no settings, which ends a turn's start.
func (r *settingsReader) other() { r.turnStarted = false }

// Settings records can sit megabytes before the end of a long session.
const settingsReadLimit = 32 << 20

// lineMark is the end of the last whole line a read saw, with a checksum of
// the bytes before it, so a later read can tell an append from a rewrite.
type lineMark struct {
	End int64  `json:"end,omitzero"`
	Sum uint64 `json:"sum,omitzero"`
}

const lineMarkSpan = 256

func markAt(f *os.File, end int64) (lineMark, bool) {
	if end <= 0 {
		return lineMark{}, end == 0
	}
	buffer := make([]byte, min(lineMarkSpan, end))
	if _, err := f.ReadAt(buffer, end-int64(len(buffer))); err != nil || buffer[len(buffer)-1] != '\n' {
		return lineMark{}, false
	}
	sum := fnv.New64a()
	_, _ = sum.Write(buffer)
	return lineMark{end, sum.Sum64()}, true
}

// reverseLines visits complete lines from the end of path backwards, down to
// the line where from ends and reading at most limit bytes. Only lines that
// want accepts are decoded. The returned mark is where a later read of the
// same growing file starts. A file rewritten before from is an error.
func reverseLines(ctx context.Context, path string, from lineMark, limit int64, want func([]byte) bool, visit func(map[string]any) error) (lineMark, error) {
	f, err := os.Open(path)
	if err != nil {
		return lineMark{}, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return lineMark{}, err
	}
	start, position, used, end := from.End, info.Size(), int64(0), from.End
	if start > position {
		return lineMark{}, errors.New("The file is shorter than the earlier read")
	}
	if mark, ok := markAt(f, start); !ok || mark != from {
		return lineMark{}, errors.New("The file changed before the earlier read's end")
	}
	finish := func(err error) (lineMark, error) {
		mark, ok := markAt(f, end)
		if !ok {
			mark = lineMark{}
		}
		return mark, stopped(err)
	}
	chunk := make([]byte, 64<<10)
	var carry []byte
	last := true
	for position > start && used < limit {
		if err := ctx.Err(); err != nil {
			return lineMark{}, err
		}
		n := min(int64(len(chunk)), position-start, limit-used)
		position -= n
		used += n
		if _, err := f.ReadAt(chunk[:n], position); err != nil && err != io.EOF {
			return lineMark{}, err
		}
		data := append(append([]byte{}, chunk[:n]...), carry...)
		for {
			index := bytes.LastIndexByte(data, '\n')
			if index < 0 {
				break
			}
			if last {
				end, last = position+int64(index)+1, false
			}
			if err := visitWanted(data[index+1:], want, visit); err != nil {
				return finish(err)
			}
			data = data[:index]
		}
		carry = data
	}
	// The first line is only whole when the read reached start.
	if position == start {
		return finish(visitWanted(carry, want, visit))
	}
	return finish(nil)
}
func visitWanted(line []byte, want func([]byte) bool, visit func(map[string]any) error) error {
	if len(line) == 0 || !want(line) {
		return nil
	}
	var d map[string]any
	if json.Unmarshal(line, &d) != nil || d == nil {
		return nil
	}
	return visit(d)
}
func stopped(err error) error {
	if errors.Is(err, errStop) {
		return nil
	}
	return err
}

var (
	threadSettingsMarker = []byte(`"thread_settings"`)
	assistantMarker      = []byte(`"assistant"`)
	ultracodeMarker      = []byte(`ultra_effort_`)
)

// codexRolloutTier is the newest settings event's service tier: the tier an
// idle Codex session uses next. A rollout without one has no known tier.
func codexRolloutTier(ctx context.Context, path string) string {
	speed, _, _, _ := codexRolloutTierFrom(ctx, path, lineMark{})
	return speed
}

// codexRolloutTierFrom reads the lines after from; found is false when they
// hold no settings event.
func codexRolloutTierFrom(ctx context.Context, path string, from lineMark) (speed string, found bool, to lineMark, err error) {
	to, err = reverseLines(ctx, path, from, settingsReadLimit, func(line []byte) bool { return bytes.Contains(line, threadSettingsMarker) }, func(d map[string]any) error {
		settings, ok := codexThreadSettings(d)
		if !ok {
			return nil
		}
		speed, found = settings.Speed, true
		return errStop
	})
	return speed, found, to, err
}

// claudeTranscriptRead is what a backwards read of a transcript, or of the
// lines appended since an earlier read, found. reply and marked say whether a
// main-chain reply and an ultracode marker were among those lines.
type claudeTranscriptRead struct {
	settings      runtimeSettings
	reply, marked bool
	to            lineMark
}

// claudeTranscriptSettings reads the newest main-chain reply's model, speed and
// effort (carrying the newest earlier effort when that reply has none) and,
// when markers is set, the newest ultracode marker. Claude Code decides
// ultracode from the same markers; typed keywords such as ultrathink do not count.
func claudeTranscriptSettings(ctx context.Context, path string, markers bool) runtimeSettings {
	read, _ := claudeTranscriptFrom(ctx, path, lineMark{}, markers)
	return read.settings
}

func claudeTranscriptFrom(ctx context.Context, path string, from lineMark, markers bool) (claudeTranscriptRead, error) {
	var result claudeTranscriptRead
	// Once the reply and its effort are known, only marker lines are decoded.
	want := func(line []byte) bool {
		return markers && !result.marked && bytes.Contains(line, ultracodeMarker) ||
			(!result.reply || result.settings.Effort == "") && bytes.Contains(line, assistantMarker)
	}
	to, err := reverseLines(ctx, path, from, settingsReadLimit, want, func(d map[string]any) error {
		if !claudeMainChain(d) {
			return nil
		}
		switch str(d["type"]) {
		case "attachment":
			kind := str(object(d["attachment"])["type"])
			if markers && !result.marked && (kind == "ultra_effort_enter" || kind == "ultra_effort_exit") {
				result.settings.Ultracode, result.marked = kind == "ultra_effort_enter", true
			}
		case "assistant":
			settings := claudeMessageSettings(d)
			if settings.Model == "" {
				return nil
			}
			if !result.reply {
				result.settings.Model, result.settings.Speed, result.reply = settings.Model, settings.Speed, true
			}
			if result.settings.Effort == "" {
				result.settings.Effort = settings.Effort
			}
		}
		if result.reply && result.settings.Effort != "" && (result.marked || !markers) {
			return errStop
		}
		return nil
	})
	result.to = to
	return result, err
}

// over lays the settings of appended lines over a session read before them:
// each value the new lines hold replaces the earlier one.
func (r claudeTranscriptRead) over(s *Session) {
	if r.reply {
		s.Model, s.Speed = r.settings.Model, r.settings.Speed
	}
	if r.settings.Effort != "" {
		s.Effort = r.settings.Effort
	}
	if r.marked {
		s.Ultracode = r.settings.Ultracode
	}
}

// claudeResumeSettings fills an effort or speed that Camp left to the session.
// claude --resume starts at the settings default effort with Fast off, so a
// reply only keeps the session's settings when it names them. Ultracode is
// not forwarded: Camp's replies run without tools.
func (a *App) claudeResumeSettings(ctx context.Context, s Session, model, effort, speed string) (string, string) {
	path := findTranscript(Source{Root: s.Root}, s.SessionID)
	if effort != "" && speed != "" || path == "" {
		return effort, speed
	}
	var current Session
	claudeTranscriptSettings(ctx, path, false).apply(&current)
	claudeDesktopSettings(&current, claudeMetadata(filepath.Dir(s.Root))[s.SessionID])
	if model == "" {
		model = s.Model
	}
	capabilities := capabilitiesFor(s, model)
	if effort == "" && slices.Contains(capabilities.Efforts, current.Effort) {
		effort = current.Effort
	}
	if speed == "" && current.Speed == "fast" && slices.Contains(capabilities.Speeds, "fast") {
		speed = "fast"
	}
	return effort, speed
}

// claudeDesktopSettings applies Claude Desktop's per-session settings, which
// follow its toggles before the next prompt and are not changed by a reply
// that ran at defaults elsewhere. Without them, ultracode stays as the
// transcript markers left it. Ultracode only runs on models with xhigh effort.
func claudeDesktopSettings(s *Session, meta map[string]any) {
	if meta != nil {
		if s.Model == "" {
			s.Model = observedModel(meta["model"])
		}
		if effort := observedEffort(meta["effort"]); effort != "" {
			s.Effort = effort
		}
		s.Ultracode = boolean(object(meta["sessionSettings"])["ultracode"])
	}
	model, _, _ := strings.Cut(s.Model, "[")
	if s.Ultracode && !slices.Contains(claudeCapabilities(model).Efforts, "xhigh") {
		s.Ultracode = false
	}
}
