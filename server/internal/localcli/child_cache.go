package localcli

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"time"
)

// Each status poll runs in a new helper process. Facts derived from subagent
// files persist between polls in activity-cache.json, stamped with each file's
// modification time and size, so a poll re-reads only the files that changed.
// Entries unused for a day expire; past the entry cap the least recently used
// go first.
const (
	childCacheEntries = 8192
	childCacheExpiry  = 24 * 60 * 60
)

type cachedFacts struct {
	Signature [2]int64       `json:"signature"`
	Seen      int64          `json:"seen"`
	Value     string         `json:"value,omitempty"`
	Agents    []journalAgent `json:"agents,omitempty"`
}

type childCache struct {
	Files map[string]cachedFacts `json:"files"`
	// Bytes this poll may still read from changed files, and when the current
	// parent's reads stop. Past either, a changed file keeps the facts saved by
	// an earlier poll, even from an older version, until a later poll has room.
	budget int64
	until  time.Time
	dirty  bool
}

func loadChildCache(path string, budget int64) *childCache {
	cache := &childCache{}
	if readJSON(path, cache) != nil || cache.Files == nil {
		cache.Files = map[string]cachedFacts{}
	}
	cache.budget = budget
	return cache
}

// facts returns what derive found in path. With a cache, derive runs only when
// the file changed since the saved facts and this poll still has time and
// budget; a nil cache always runs it.
func (c *childCache) facts(ctx context.Context, kind, path string, info os.FileInfo, cost int64, derive func(context.Context) (cachedFacts, error)) (cachedFacts, error) {
	if c == nil {
		return derive(ctx)
	}
	key := kind + ":" + path
	signature := [2]int64{info.ModTime().UnixNano(), info.Size()}
	saved, ok := c.Files[key]
	now := time.Now()
	if ok && (saved.Signature == signature || ctx.Err() != nil || c.budget <= 0 || !now.Before(c.until)) {
		// Refresh the use time coarsely so unchanged files do not rewrite the cache every poll.
		if now.Unix()-saved.Seen > 60*60 {
			saved.Seen = now.Unix()
			c.Files[key] = saved
			c.dirty = true
		}
		return saved, nil
	}
	if ctx.Err() != nil || c.budget <= 0 || !now.Before(c.until) {
		return cachedFacts{}, nil
	}
	c.budget -= cost
	read, cancel := context.WithDeadline(ctx, c.until)
	defer cancel()
	value, err := derive(read)
	if read.Err() != nil {
		// A read cut short describes no version of the file.
		return saved, nil
	}
	if err != nil {
		return value, err
	}
	value.Signature, value.Seen = signature, now.Unix()
	c.Files[key] = value
	c.dirty = true
	return value, nil
}

func (c *childCache) save(path string) {
	now := time.Now().Unix()
	for key, value := range c.Files {
		if now-value.Seen > childCacheExpiry {
			delete(c.Files, key)
			c.dirty = true
		}
	}
	if len(c.Files) > childCacheEntries {
		keys := make([]string, 0, len(c.Files))
		for key := range c.Files {
			keys = append(keys, key)
		}
		sort.Slice(keys, func(i, j int) bool { return c.Files[keys[i]].Seen < c.Files[keys[j]].Seen })
		for _, key := range keys[:len(keys)-childCacheEntries] {
			delete(c.Files, key)
		}
		c.dirty = true
	}
	if !c.dirty {
		return
	}
	// A lost cache only makes the next poll slower, so skip the disk flush
	// saveJSON makes for state Camp cannot rebuild.
	if os.MkdirAll(filepath.Dir(path), 0700) != nil {
		return
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".camp-cache-*")
	if err != nil {
		return
	}
	defer os.Remove(f.Name())
	err = f.Chmod(0600)
	if err == nil {
		err = json.NewEncoder(f).Encode(c)
	}
	if closeErr := f.Close(); err == nil && closeErr == nil {
		_ = os.Rename(f.Name(), path)
	}
}
