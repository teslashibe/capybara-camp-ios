package localcli

import (
	"bufio"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

type Child struct {
	ID        string  `json:"id"`
	SessionID string  `json:"sessionID"`
	Name      string  `json:"name"`
	Phase     string  `json:"phase"`
	Workflow  string  `json:"workflow"`
	Status    string  `json:"status"`
	Model     string  `json:"model"`
	Path      string  `json:"path"`
	Updated   float64 `json:"updated"`
}

func tailLines(ctx context.Context, path string, size int64, visit func(int, map[string]any) error) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return err
	}
	var reader io.Reader = f
	if info.Size() > size {
		if _, err = f.Seek(-size, io.SeekEnd); err != nil {
			return err
		}
		r := bufio.NewReader(f)
		if _, err = r.ReadBytes('\n'); err != nil && err != io.EOF {
			return err
		}
		reader = r
	}
	return scanLines(ctx, reader, false, 0, visit)
}

func lastModel(ctx context.Context, path string) string {
	model := ""
	_ = tailLines(ctx, path, 256<<10, func(_ int, d map[string]any) error {
		if value := str(object(d["message"])["model"]); value != "" && value != "<synthetic>" {
			model = value
		}
		return nil
	})
	return model
}

func childrenFor(ctx context.Context, parent Session, busy bool) ([]Child, error) {
	return scanChildren(ctx, parent, busy, 0, nil)
}

func childrenForLimit(ctx context.Context, parent Session, busy bool, limit int) ([]Child, error) {
	return scanChildren(ctx, parent, busy, limit, nil)
}

// One agent in a workflow journal: its latest label and phase, and the last
// event that set its status ("started", "done", "failed" or "stopped").
type journalAgent struct {
	ID    string `json:"id"`
	Name  string `json:"name,omitempty"`
	Phase string `json:"phase,omitempty"`
	Last  string `json:"last,omitempty"`
}

func readJournal(ctx context.Context, path string, limit int) ([]journalAgent, error) {
	agents := []journalAgent{}
	index := map[string]int{}
	err := readLines(ctx, path, false, func(_ int, d map[string]any) error {
		id := str(d["agentId"])
		if id == "" {
			return nil
		}
		i, ok := index[id]
		if !ok {
			if limit > 0 && len(agents) >= limit {
				return errors.New("too many child histories")
			}
			i = len(agents)
			index[id] = i
			agents = append(agents, journalAgent{ID: id, Name: id})
		}
		switch str(d["type"]) {
		case "started":
			agents[i].Name = str(d["label"])
			if agents[i].Name == "" {
				agents[i].Name = id
			}
			agents[i].Phase = str(d["phase"])
			agents[i].Last = "started"
		case "result", "completed":
			agents[i].Last = "done"
		case "error", "failed":
			agents[i].Last = "failed"
		case "cancelled", "stopped":
			agents[i].Last = "stopped"
		}
		return nil
	})
	return agents, err
}

// scanChildren lists a parent's subagents. A status poll passes its cache so
// files that did not change since an earlier poll are not read again; every
// other caller passes nil and reads each file.
func scanChildren(ctx context.Context, parent Session, busy bool, limit int, cache *childCache) ([]Child, error) {
	result := []Child{}
	if err := ctx.Err(); err != nil {
		return result, err
	}
	if parent.Provider == "Codex" {
		return codexChildrenLimit(ctx, parent, limit)
	}
	if parent.Provider != "Claude" || parent.Path == "" {
		return result, nil
	}
	folder := strings.TrimSuffix(parent.Path, filepath.Ext(parent.Path))
	agents := filepath.Join(folder, "subagents")
	journals, _ := filepath.Glob(filepath.Join(agents, "workflows", "*", "journal.jsonl"))
	if limit > 0 && len(journals) > limit {
		return result, errors.New("too many child histories")
	}
	latest := ""
	var updated int64
	stats := map[string]os.FileInfo{}
	for _, path := range journals {
		if info, err := os.Stat(path); err == nil {
			stats[path] = info
			if info.ModTime().UnixNano() > updated {
				updated = info.ModTime().UnixNano()
				latest = path
			}
		}
	}
	state := map[string]Child{}
	for _, path := range journals {
		info, ok := stats[path]
		if !ok {
			continue
		}
		workflow := filepath.Base(filepath.Dir(path))
		terminalPath := filepath.Join(folder, "workflows", workflow+".json")
		finished, terminal := false, ""
		if stat, err := os.Stat(terminalPath); err == nil && stat.Mode().IsRegular() {
			finished = true
			facts, _ := cache.facts(ctx, "terminal", terminalPath, stat, stat.Size(), func(context.Context) (cachedFacts, error) {
				var value map[string]any
				_ = readJSON(terminalPath, &value)
				switch status := str(value["status"]); status {
				case "cancelled", "stopped", "failed":
					return cachedFacts{Value: status}, nil
				}
				return cachedFacts{}, nil
			})
			terminal = facts.Value
		}
		facts, err := cache.facts(ctx, "journal", path, info, info.Size(), func(ctx context.Context) (cachedFacts, error) {
			agents, err := readJournal(ctx, path, limit)
			return cachedFacts{Agents: agents}, err
		})
		if err != nil && (ctx.Err() != nil || limit > 0) {
			return result, err
		}
		for _, agent := range facts.Agents {
			status := "unknown"
			switch agent.Last {
			case "started":
				if busy && path == latest && !finished {
					status = "running"
				}
			case "done", "failed", "stopped":
				status = agent.Last
			}
			if (status == "running" || status == "unknown") && terminal != "" {
				status = terminal
			}
			state[workflow+":"+agent.ID] = Child{Name: agent.Name, Phase: agent.Phase, Status: status}
		}
		if limit > 0 && len(state) > limit {
			return result, errors.New("too many child histories")
		}
	}
	scripts := map[string]string{}
	err := filepath.WalkDir(agents, func(path string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			if os.IsNotExist(walkErr) {
				return nil
			}
			return walkErr
		}
		if d.IsDir() || !strings.HasPrefix(d.Name(), "agent-") || !strings.HasSuffix(d.Name(), ".jsonl") {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		id := strings.TrimSuffix(strings.TrimPrefix(d.Name(), "agent-"), ".jsonl")
		workflow := filepath.Base(filepath.Dir(path))
		if filepath.Dir(path) == agents {
			workflow = ""
		}
		var meta map[string]any
		_ = readJSON(strings.TrimSuffix(path, ".jsonl")+".meta.json", &meta)
		row, known := state[workflow+":"+id]
		if !known {
			row.Status = "unknown"
			done, _ := cache.facts(ctx, "done", path, info, min(info.Size(), 128<<10), func(ctx context.Context) (cachedFacts, error) {
				facts := cachedFacts{}
				err := tailLines(ctx, path, 128<<10, func(_ int, d map[string]any) error {
					if str(d["type"]) == "system" && str(d["subtype"]) == "stop_hook_summary" {
						facts.Value = "done"
					}
					return nil
				})
				return facts, err
			})
			if done.Value == "done" {
				row.Status = "done"
			}
		}
		model, _ := cache.facts(ctx, "model", path, info, min(info.Size(), 256<<10), func(ctx context.Context) (cachedFacts, error) {
			return cachedFacts{Value: lastModel(ctx, path)}, nil
		})
		row.ID = workflow + ":" + id
		row.SessionID = id
		row.Path = path
		row.Model = model.Value
		if row.Name == "" {
			row.Name = str(meta["description"])
		}
		if row.Name == "" {
			row.Name = id
		}
		if row.Phase == "" {
			row.Phase = str(meta["workflowPhase"])
		}
		row.Workflow = workflow
		if workflow != "" {
			name, ok := scripts[workflow]
			if !ok {
				name = workflow
				matches, _ := filepath.Glob(filepath.Join(folder, "workflows", "scripts", "*"+workflow+".js"))
				if len(matches) > 0 {
					name = strings.TrimSuffix(strings.TrimSuffix(filepath.Base(matches[0]), ".js"), "-"+workflow)
				}
				scripts[workflow] = name
			}
			row.Workflow = name
		}
		row.Updated = float64(info.ModTime().UnixNano()) / 1e9
		result = append(result, row)
		if limit > 0 && len(result) > limit {
			return errors.New("too many child histories")
		}
		return ctx.Err()
	})
	// A scan stopped early still lists running subagents first.
	sort.Slice(result, func(i, j int) bool {
		if (result[i].Status == "running") != (result[j].Status == "running") {
			return result[i].Status == "running"
		}
		return result[i].Updated > result[j].Updated
	})
	return result, err
}

func codexChildren(ctx context.Context, parent Session) ([]Child, error) {
	return codexChildrenLimit(ctx, parent, 0)
}

func codexChildrenLimit(ctx context.Context, parent Session, limit int) ([]Child, error) {
	result := []Child{}
	path := filepath.Join(parent.Root, "state_5.sqlite")
	if !isFile(path) {
		return result, nil
	}
	db, err := openReadDB(path)
	if err != nil {
		return result, err
	}
	defer db.Close()
	cols, err := tableColumns(ctx, db, "threads")
	if err != nil {
		return result, err
	}
	for _, key := range []string{"id", "title", "rollout_path", "updated_at"} {
		if !cols[key] {
			return result, nil
		}
	}
	extra := []string{}
	for _, key := range []string{"model", "agent_nickname", "agent_role"} {
		if cols[key] {
			extra = append(extra, key)
		}
	}
	query := `WITH RECURSIVE children(id) AS (SELECT child_thread_id FROM thread_spawn_edges WHERE parent_thread_id=?
UNION SELECT e.child_thread_id FROM thread_spawn_edges e JOIN children c ON e.parent_thread_id=c.id)
SELECT t.id,t.title,t.rollout_path,t.updated_at`
	for _, key := range extra {
		query += ",t." + key
	}
	query += ` FROM threads t JOIN children c ON t.id=c.id WHERE t.id<>?`
	args := []any{parent.SessionID, parent.SessionID}
	if limit > 0 {
		query += " LIMIT ?"
		args = append(args, limit+1)
	}
	rows, err := db.QueryContext(ctx, query, args...)
	if err != nil {
		if ctx.Err() != nil {
			return result, ctx.Err()
		}
		return result, nil
	}
	defer rows.Close()
	for rows.Next() {
		values := make([]any, 4+len(extra))
		refs := make([]any, len(values))
		for i := range refs {
			refs[i] = &values[i]
		}
		if err := rows.Scan(refs...); err != nil {
			return result, err
		}
		row := Child{ID: str(values[0]), SessionID: str(values[0]), Name: str(values[1]), Path: str(values[2]), Updated: number(values[3]), Status: "unknown", Workflow: "Codex subagent"}
		for i, key := range extra {
			switch key {
			case "model":
				row.Model = str(values[4+i])
			case "agent_nickname":
				if name := str(values[4+i]); name != "" {
					row.Name = name
				}
			case "agent_role":
				row.Phase = str(values[4+i])
			}
		}
		result = append(result, row)
		if limit > 0 && len(result) > limit {
			return nil, errors.New("too many child histories")
		}
	}
	return result, rows.Err()
}
