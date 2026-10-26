package localcli

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type ActivityRequest struct {
	Sources    []Source `json:"sources"`
	SelectedID string   `json:"selectedID"`
}

type LiveState struct {
	ID        string  `json:"id"`
	SourceID  string  `json:"sourceID"`
	State     string  `json:"state"`
	Model     string  `json:"model"`
	Effort    string  `json:"effort,omitempty"`
	Speed     string  `json:"speed,omitempty"`
	Ultracode bool    `json:"ultracode,omitempty"`
	Children  []Child `json:"children"`
	Owner     string  `json:"owner"`
	PID       int     `json:"pid"`
}

type ActivityResult struct {
	Activity   []LiveState        `json:"activity"`
	Sessions   []Session          `json:"sessions"`
	Models     map[string][]Model `json:"models"`
	Errors     map[string]string  `json:"errors"`
	ObservedAt float64            `json:"observedAt"`
}

func (a *App) liveClaude(ctx context.Context, source Source) ([]map[string]any, error) {
	registries, _ := filepath.Glob(filepath.Join(source.Root, "sessions", "*.json"))
	if len(registries) == 0 {
		return []map[string]any{}, nil
	}
	out, err := a.probe(ctx, Session{Provider: "Claude", Root: source.Root}, []string{"claude", "--safe-mode", "agents", "--json"}, 8*time.Second)
	if err != nil {
		return nil, err
	}
	var rows []any
	if err = json.Unmarshal(out, &rows); err != nil || rows == nil {
		return nil, errors.New("Claude returned invalid live status")
	}
	result := []map[string]any{}
	for _, value := range rows {
		row := object(value)
		if str(row["sessionId"]) != "" {
			result = append(result, row)
		}
	}
	return result, nil
}

func findTranscript(source Source, id string) string {
	if id == "" || len(id) > 256 || id == "." || id == ".." || strings.ContainsAny(id, "/\\\x00*?[]") {
		return ""
	}
	// Enumerate project folders rather than interpreting provider IDs as glob
	// patterns or paths outside this selected profile.
	entries, err := os.ReadDir(filepath.Join(source.Root, "projects"))
	if err != nil {
		return ""
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		path := filepath.Join(source.Root, "projects", entry.Name(), id+".jsonl")
		if isFile(path) {
			return path
		}
	}
	return ""
}

// Limits on one status poll. Each parent's subagent scan gets a read deadline
// and a hard deadline, and the whole poll one read budget. Files left unread
// keep the facts saved by earlier polls; a parent past its hard deadline keeps
// the subagents listed so far, and profiles left when the poll's deadline
// passes report a timeout. Tests shorten the limits and stall the scan.
var (
	claudeActivityTime   = 30 * time.Second
	claudeChildReadTime  = 2 * time.Second
	claudeChildScanTime  = 5 * time.Second
	claudeChildReadBytes = int64(64 << 20)
	activityChildren     = scanChildren
)

func (a *App) Activity(parent context.Context, request ActivityRequest) (ActivityResult, error) {
	ctx, cancel := context.WithTimeout(parent, claudeActivityTime)
	defer cancel()
	result := ActivityResult{Activity: []LiveState{}, Sessions: []Session{}, Models: map[string][]Model{}, Errors: map[string]string{}}
	if len(request.Sources) > 256 {
		return result, errors.New("Too many source profiles in one status request")
	}
	cachePath := filepath.Join(a.Config.Support, "activity-cache.json")
	cache := loadChildCache(cachePath, claudeChildReadBytes)
	metadata := map[string]map[string]map[string]any{}
	for _, source := range request.Sources {
		if err := parent.Err(); err != nil {
			return result, err
		}
		result.Models[source.ID] = modelsFor(source)
		if source.Provider != "Claude" {
			continue
		}
		if ctx.Err() != nil {
			// Only the profiles this poll could not reach report an error.
			result.Errors[source.ID] = "Live status timed out"
			continue
		}
		rows, err := a.liveClaude(ctx, source)
		if err != nil {
			if parent.Err() != nil {
				return result, parent.Err()
			}
			result.Errors[source.ID] = err.Error()
			continue
		}
		home := filepath.Dir(source.Root)
		if metadata[home] == nil {
			metadata[home] = claudeMetadata(home)
		}
		for _, row := range rows {
			id := str(row["sessionId"])
			path := findTranscript(source, id)
			if path == "" {
				continue
			}
			info, err := os.Stat(path)
			if err != nil {
				continue
			}
			state := map[string]string{"busy": "running", "idle": "idle", "waiting": "waiting", "waiting_for_input": "waiting"}[str(row["status"])]
			if state == "" {
				state = "unknown"
			}
			meta := metadata[home][id]
			title := str(meta["title"])
			if title == "" {
				title = str(row["name"])
			}
			s := makeSession(source, id, title, str(row["cwd"]), path, float64(info.ModTime().UnixNano())/1e9)
			claudeTranscriptSettings(ctx, path, meta == nil).apply(&s)
			claudeDesktopSettings(&s, meta)
			children := []Child{}
			if (state == "running" || s.ID == request.SelectedID) && ctx.Err() == nil {
				// A slow, partial or missing child scan never invalidates the
				// parent's live state returned by the CLI, nor the other
				// sessions observed in this poll.
				scan, cancelScan := context.WithTimeout(ctx, claudeChildScanTime)
				cache.until = time.Now().Add(claudeChildReadTime)
				children, _ = activityChildren(scan, s, state == "running", 0, cache)
				cancelScan()
				if children == nil {
					children = []Child{}
				}
			}
			result.Activity = append(result.Activity, LiveState{ID: s.ID, SourceID: source.ID, State: state, Model: s.Model, Effort: s.Effort, Speed: s.Speed, Ultracode: s.Ultracode, Children: children, Owner: "Claude Code", PID: int(number(row["pid"]))})
			result.Sessions = append(result.Sessions, s)
		}
	}
	if err := parent.Err(); err != nil {
		return result, err
	}
	cache.save(cachePath)
	result.ObservedAt = float64(time.Now().UnixNano()) / 1e9
	return result, nil
}

func (a *App) assertClaudeAvailable(ctx context.Context, s Session) error {
	if s.IsSubagent {
		return errors.New("Subagents are read-only in Camp. Continue their parent session")
	}
	rows, err := a.liveClaude(ctx, Source{Root: s.Root, Provider: "Claude"})
	if err != nil {
		return err
	}
	for _, row := range rows {
		if str(row["sessionId"]) == s.SessionID {
			return errors.New("This session is open in Claude Code. Close it there before sending from Camp")
		}
	}
	return nil
}
