package localcli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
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

// reverseLines visits complete lines from the end of path backwards, reading at
// most limit bytes. Only lines containing one of markers are decoded.
func reverseLines(ctx context.Context, path string, limit int64, markers [][]byte, visit func(map[string]any) error) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return err
	}
	position, used := info.Size(), int64(0)
	chunk := make([]byte, 64<<10)
	var carry []byte
	for position > 0 && used < limit {
		if err := ctx.Err(); err != nil {
			return err
		}
		n := min(int64(len(chunk)), position, limit-used)
		position -= n
		used += n
		if _, err := f.ReadAt(chunk[:n], position); err != nil && err != io.EOF {
			return err
		}
		data := append(append([]byte{}, chunk[:n]...), carry...)
		for {
			index := bytes.LastIndexByte(data, '\n')
			if index < 0 {
				break
			}
			if err := visitMarked(data[index+1:], markers, visit); err != nil {
				return stopped(err)
			}
			data = data[:index]
		}
		carry = data
	}
	// The first line is only whole when the read reached the start of the file.
	if position == 0 {
		return stopped(visitMarked(carry, markers, visit))
	}
	return nil
}
func visitMarked(line []byte, markers [][]byte, visit func(map[string]any) error) error {
	if !slices.ContainsFunc(markers, func(marker []byte) bool { return bytes.Contains(line, marker) }) {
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

// codexRolloutTier is the newest settings event's service tier: the tier an
// idle Codex session uses next. A rollout without one has no known tier.
func codexRolloutTier(ctx context.Context, path string) string {
	speed := ""
	_ = reverseLines(ctx, path, settingsReadLimit, [][]byte{[]byte(`"thread_settings"`)}, func(d map[string]any) error {
		settings, ok := codexThreadSettings(d)
		if !ok {
			return nil
		}
		speed = settings.Speed
		return errStop
	})
	return speed
}

// claudeTranscriptSettings reads the newest main-chain reply's model, speed and
// effort (carrying the newest earlier effort when that reply has none) and,
// when markers is set, the newest ultracode marker. Claude Code decides
// ultracode from the same markers; typed keywords such as ultrathink do not count.
func claudeTranscriptSettings(ctx context.Context, path string, markers bool) runtimeSettings {
	var result runtimeSettings
	found, marked := false, !markers
	_ = reverseLines(ctx, path, settingsReadLimit, [][]byte{[]byte(`"assistant"`), []byte(`ultra_effort_`)}, func(d map[string]any) error {
		if !claudeMainChain(d) {
			return nil
		}
		switch str(d["type"]) {
		case "attachment":
			kind := str(object(d["attachment"])["type"])
			if !marked && (kind == "ultra_effort_enter" || kind == "ultra_effort_exit") {
				result.Ultracode, marked = kind == "ultra_effort_enter", true
			}
		case "assistant":
			settings := claudeMessageSettings(d)
			if settings.Model == "" {
				return nil
			}
			if !found {
				result.Model, result.Speed, found = settings.Model, settings.Speed, true
			}
			if result.Effort == "" {
				result.Effort = settings.Effort
			}
		}
		if found && result.Effort != "" && marked {
			return errStop
		}
		return nil
	})
	return result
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
