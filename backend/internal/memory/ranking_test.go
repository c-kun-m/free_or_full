package memory

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"
)

// The oracle ranks the full posting union, including matches below the cap.
// Only the certified prefix may leave the store, even when a lower-scored
// result is marked high priority. Exercise the same query across two owners.
func TestRankingPoolPrefixMatchesExhaustiveOrder(t *testing.T) {
	db := retrievalDB(t)
	if _, err := Open(db); err != nil {
		t.Fatal(err)
	}
	tx, err := db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	for i := range 1100 {
		owner := "phone"
		if i >= 1000 {
			owner = "second"
		}
		words := []string{"common"}
		for j, step := range []int{2, 3, 5, 13, 29, 67, 181, 277} {
			if (i/3+i)%step == 0 || i < 10 {
				words = append(words, fmt.Sprintf("topic%d", j))
			}
		}
		// A term that never co-occurs with "common" must never be
		// forwarded as a tie, even if it has higher priority.
		if i >= 975 && i < 1000 {
			words = []string{"isolated"}
		}
		if i < 512 {
			words = append(words, "boundary")
		}
		if i < 513 {
			words = append(words, "overflow")
		}
		item := Entry{ID: fmt.Sprintf("item-%d", i), Text: strings.Join(words, " ") + fmt.Sprintf(" #%d", i)}
		_, err = tx.Exec(`INSERT INTO memories(id,owner,category,body,state,version,updated,priority,private,local_only,archived,tentative,expires)
        VALUES(?,?,'memory',?,'confirmed',?,?,?,?,?,?,?,?)`, item.ID, owner, item.Text, 1+i%3, fmt.Sprintf("2026-01-%02d", 1+i/50),
			i%4, i%17 == 0, i%23 == 0, i%29 == 0, i%37 == 0, i%47 == 0)
		if err != nil {
			t.Fatal(err)
		}
		if err = index(tx, item); err != nil {
			t.Fatal(err)
		}
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	for _, o := range []string{"phone", "second"} {
		for _, q := range []string{"common", "common overflow", "common isolated", "common boundary", "boundary", "overflow",
			"topic1 topic5 topic3", "common topic0 topic1", "topic1 topic2 topic4", "topic7 topic6 topic5 topic4 topic3 topic2 topic1 topic0 common",
			"common topic5 unknown topic4 topic6", "unseen common", "common topic7", "common topic5 isolated", "topic4 common topic4",
			"common topic1 " + strings.Repeat("other ", 17)} {
			keys, _ := json.Marshal(terms(q, 64))
			rows, err := db.Query(`WITH hits AS (
                SELECT id,count(*) AS score FROM memory_terms WHERE owner=?1 AND term IN(SELECT value FROM json_each(?2)) GROUP BY id
            ) SELECT m.id,m.version,m.priority,m.body FROM hits h JOIN memories m ON m.id=h.id
            WHERE m.owner=?1 AND `+eligibleSQL+` ORDER BY h.score DESC,m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 16`, o, string(keys), false)
			if err != nil {
				t.Fatal(err)
			}
			var all []RankNote
			for rows.Next() {
				var x RankNote
				if err := rows.Scan(&x.ID, &x.Version, &x.Priority, &x.Text); err != nil {
					t.Fatal(err)
				}
				all = append(all, x)
			}
			if err := rows.Err(); err != nil {
				t.Fatal(err)
			}
			rows.Close()
			got, err := RankingPool(t.Context(), db, o, q)
			if err != nil || len(got) > len(all) || !slices.Equal(got, all[:len(got)]) {
				t.Fatalf("owner=%s %q: candidate list is not a prefix of complete ranking (%d of %d): %v", o, q, len(got), len(all), err)
			}
			if o == "second" && len(got) != len(all) {
				t.Fatalf("small device %q lost results", q)
			}
			if o != "phone" {
				continue
			}
			switch q {
			case "common", "overflow", "common overflow", "common isolated", "unseen common":
				if len(got) != 0 {
					t.Errorf("unsafe tie or partial list for %q", q)
				}
			case "boundary", "common boundary", "common topic5 unknown topic4 topic6":
				if len(got) != 16 {
					t.Errorf("lost verified prefix for %q: %d", q, len(got))
				}
			case "common topic7":
				if len(got) < 5 || len(got) >= 16 {
					t.Errorf("short prefix for %q: %d", q, len(got))
				}
			}
		}
	}
	canceled, cancel := context.WithCancel(t.Context())
	cancel()
	if got, err := RankingPool(canceled, db, "phone", "common boundary"); !errors.Is(err, context.Canceled) || len(got) != 0 {
		t.Fatal("canceled request included notes", err)
	}
}
