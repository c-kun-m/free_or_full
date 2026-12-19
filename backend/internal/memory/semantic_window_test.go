//go:build evalsemantic

package memory

import (
	"slices"
	"testing"

	"phoneassistant/internal/benchclock"
)

func TestSemanticExpansionLimits(t *testing.T) {
	db := retrievalDB(t)
	if _, err := Open(db); err != nil {
		t.Fatal(err)
	}
	// A very common term exceeds the diagnostic reader's fixed posting
	// budget. No partial set of arbitrary IDs should be forwarded.
	if _, err := db.Exec("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<513) INSERT INTO memories(id,owner,category,body,state,version,updated) SELECT printf('%032x',x),'phone','memory','keyword '||x,'confirmed',1,'2026-01-01' FROM n; INSERT INTO memory_terms(owner,term,id) SELECT owner,'keyword',id FROM memories"); err != nil {
		t.Fatal(err)
	}
	if rows, err := EvaluationMatching(db, "phone", "keyword"); err != nil || len(rows) != 0 {
		t.Fatal("oversized pool", err, len(rows))
	}
	if _, err := db.Exec("DELETE FROM memories WHERE id=printf('%032x',513)"); err != nil {
		t.Fatal(err)
	}
	if rows, err := EvaluationMatching(db, "phone", "keyword"); err != nil || len(rows) != 16 || rows[0] != "keyword 512" {
		t.Fatal("unexpected boundary", err, len(rows))
	}
	if rows, err := EvaluationMatching(db, "second", "keyword"); err != nil || len(rows) != 0 {
		t.Fatal("wrong owner", err)
	}
}

func BenchmarkSemanticWindow(b *testing.B) {
	store := benchmarkStore(b, 100000, true)
	for _, q := range []struct {
		name, query string
		count       int
	}{
		{"RareHan", "西湖龙井", 0}, {"CommonHan", "喜欢燕麦咖啡", 0}, {"Mixed", "燕麦咖啡 西湖龙井", 0},
		{"Selective", "7250", 1},
	} {
		b.Run(q.name, func(b *testing.B) {
			timer := benchclock.New()
			times := make([]float64, 0, b.N)
			b.ResetTimer()
			for range b.N {
				start := timer()
				rows, err := EvaluationMatching(store.DB, "phone", q.query)
				times = append(times, timer()-start)
				if err != nil || len(rows) != q.count {
					b.Fatalf("%v, %d", err, len(rows))
				}
			}
			b.StopTimer()
			slices.Sort(times)
			b.ReportMetric(times[(b.N-1)/2], "p50-us")
			b.ReportMetric(times[(95*b.N-1)/100], "p95-us")
		})
	}
}
