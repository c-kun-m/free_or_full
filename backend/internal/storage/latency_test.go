package storage

import (
	"path/filepath"
	"slices"
	"testing"
	"time"
)

// Diagnostic only. Both settings are exercised on fresh temporary databases.
// The actual service always uses synchronous=FULL.
func BenchmarkRecordCommit(b *testing.B) {
	for _, level := range []string{"FULL", "NORMAL"} {
		b.Run(level, func(b *testing.B) {
			db, err := Open(filepath.Join(b.TempDir(), "bench.sqlite"))
			if err != nil {
				b.Fatal(err)
			}
			defer db.DB.Close()
			if _, err = db.DB.Exec("PRAGMA synchronous=" + level); err != nil {
				b.Fatal(err)
			}
			if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('p','phone',x'01')"); err != nil {
				b.Fatal(err)
			}
			r := Record{ID: ID(), Device: "p", Status: "running", Command: Command{Prompt: "hold", RequestID: "perf"}, Chat: &Chat{TaskIDs: []string{}}}
			if err = db.Save(&r, []byte("digest")); err != nil {
				b.Fatal(err)
			}
			samples := make([]time.Duration, 0, b.N)
			b.ResetTimer()
			for range b.N {
				start := time.Now()
				if err = db.Save(&r, nil); err != nil {
					b.Fatal(err)
				}
				samples = append(samples, time.Since(start))
			}
			b.StopTimer()
			slices.Sort(samples)
			b.ReportMetric(float64(samples[(len(samples)*95-1)/100].Microseconds()), "us/p95")
		})
	}
}
