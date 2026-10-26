package localcli

import (
	"path/filepath"
	"testing"
	"time"
)

// A recent thread's title or settings can change without its timestamp
// moving; the next commit still fetches it, so the card matches Scan.
func TestSessionFeedRefetchesRecentRowsWithoutTimestamp(t *testing.T) {
	a := feedFixture(t)
	root := canonicalRoot(t, filepath.Join(a.Config.Home, ".codex"))
	db := codexWriter(t, root)
	insertThread(t, db, "t1", "First title", time.Now().Add(-time.Minute).UnixMilli(), "cli")
	f, state := startFeed(t, a)
	id := "Codex:" + root
	if _, err := db.Exec("UPDATE threads SET title='Generated title', model='gpt-other' WHERE id='t1'"); err != nil {
		t.Fatal(err)
	}
	if upserts, _ := step(t, f, state, feedInput{Codex: []string{id}}); len(upserts) != 1 || upserts[0].Title != "Generated title" || upserts[0].Model != "gpt-other" {
		t.Fatal("a column change without a timestamp was missed", upserts)
	}
	requireScan(t, a, state)
}
