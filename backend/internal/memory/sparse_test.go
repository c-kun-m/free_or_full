package memory

import (
	"context"
	"database/sql"
	"errors"
	"slices"
	"testing"
	"time"
)

func TestUncommonMatchesProvesRecentTiesOnly(t *testing.T) {
	db := retrievalDB(t)
	if _, err := Open(db); err != nil {
		t.Fatal(err)
	}
	// A single rare match is much older than the common-only notes.
	// All dates tie, so rowid and the explicit priority decide the order.
	if _, err := db.Exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<800)
		INSERT INTO memories(id,owner,category,body,state,version,updated,priority,private)
		SELECT 'n'||x,'phone','memory',CASE x WHEN 50 THEN 'coffee toast' ELSE 'coffee '||x END,
		'confirmed',1,'2024-01-01',CASE x WHEN 40 THEN 3 ELSE 1 END,x=800 FROM n;
		INSERT INTO memory_terms(owner,term,id) SELECT owner,'coffee',id FROM memories;
		INSERT INTO memory_terms VALUES('phone','toast','n50');`); err != nil {
		t.Fatal(err)
	}
	for _, local := range []bool{false, true} {
		if rows, done, err := fullMatches(t.Context(), db, "second", `["coffee","toast"]`, local); err != nil || !done || len(rows) != 0 {
			t.Fatal("absent postings must finish at the first query", rows, done, err)
		}
		if _, done, err := fullMatches(t.Context(), db, "phone", `["coffee","toast"]`, local); err != nil || done {
			t.Fatal("missing recent hits do not imply no hits", done, err)
		}
		want := []string{"coffee toast", "coffee 40", "coffee 799", "coffee 798"}
		if local {
			want[2], want[3] = "coffee 800", "coffee 799"
		}
		got, err := uncommonMatches(t.Context(), db, "phone", `["coffee","toast","absent"]`, local)
		if err != nil || !slices.Equal(got, want) {
			t.Fatal("order of certified ties", got, err)
		}
	}
	// Twelve newer, hidden rows now block the proof. There are still
	// plenty of public matches below the prefix, so fall back to the
	// exact full query without mistakenly returning a partial result.
	if _, err := db.Exec("UPDATE memories SET private=1 WHERE rowid>782 OR id='n40'"); err != nil {
		t.Fatal(err)
	}
	partial, err := uncommonMatches(t.Context(), db, "phone", `["coffee","toast"]`, false)
	if err != nil || len(partial) >= 4 {
		t.Fatal("uncertain ties accepted", err, partial)
	}
	got, err := RecallContext(t.Context(), db, "phone", "coffee toast")
	want := []string{"coffee toast", "coffee 782", "coffee 781", "coffee 780"}
	if err != nil || !slices.Equal(got, want) {
		t.Fatal("fallback order", got, err)
	}
}

func TestRecallContextStopsWaitingForSingleConnection(t *testing.T) {
	db := retrievalDB(t)
	if _, err := Open(db); err != nil {
		t.Fatal(err)
	}
	conn, err := db.Conn(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	for _, recall := range []func(context.Context, *sql.DB, string, string) ([]string, error){RecallContext, RecallLocalContext} {
		for _, q := range []string{"茶", "周末应该去哪里喝茶"} {
			ctx, cancel := context.WithCancel(t.Context())
			before := db.Stats().WaitCount
			stopped := make(chan error, 1)
			go func() { _, err := recall(ctx, db, "phone", q); stopped <- err }()
			deadline := time.Now().Add(time.Second)
			for db.Stats().WaitCount == before && time.Now().Before(deadline) {
				time.Sleep(time.Millisecond)
			}
			cancel()
			if db.Stats().WaitCount == before {
				t.Fatal("test did not reach connection queue")
			}
			select {
			case err := <-stopped:
				if !errors.Is(err, context.Canceled) {
					t.Fatal("expected cancellation", err)
				}
			case <-time.After(time.Second):
				t.Fatal("read waited for unrelated transaction after cancellation")
			}
		}
	}
}
