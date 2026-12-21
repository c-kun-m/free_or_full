package memory

import (
	"crypto/sha256"
	"fmt"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"phoneassistant/internal/benchclock"
	"phoneassistant/internal/storage"
)

// Stable synthetic IDs avoid a physically sorted index by accident. Use one
// seed transaction so fixture creation never measures 10,000 fsyncs.
func benchmarkStore(b *testing.B, size int, one ...bool) *Store {
	b.Helper()
	db, err := storage.Open(filepath.Join(b.TempDir(), "memory.sqlite"))
	if err != nil {
		b.Fatal(err)
	}
	b.Cleanup(func() { db.DB.Close() })
	m, err := Open(db.DB)
	if err != nil {
		b.Fatal(err)
	}
	tx, err := db.DB.Begin()
	if err != nil {
		b.Fatal(err)
	}
	defer tx.Rollback()
	if _, err = tx.Exec("INSERT INTO devices(id,name,digest) VALUES('phone','phone',x'01'),('other','other',x'02')"); err != nil {
		b.Fatal(err)
	}
	for i := range size {
		sum := sha256.Sum256([]byte(fmt.Sprint(i)))
		device, body := "other", "晚上散步，喜欢燕麦咖啡"
		if i%5 == 0 || len(one) > 0 && one[0] {
			device, body = "phone", "早餐喜欢燕麦咖啡"
			if i%250 == 0 {
				body += "，也喝西湖龙井"
			}
		}
		entry := Entry{ID: fmt.Sprintf("%x", sum[:16]), Text: fmt.Sprintf("%s 记录 %d", body, i), State: "confirmed", Updated: time.Unix(1735689600+int64(i), 0).UTC().Format(time.RFC3339)}
		if _, err = tx.Exec("INSERT INTO memories(id,owner,category,body,state,version,updated) VALUES(?,?,'memory',?,?,1,?)", entry.ID, device, entry.Text, entry.State, entry.Updated); err != nil {
			b.Fatal(err)
		}
		if err = index(tx, entry); err != nil {
			b.Fatal(err)
		}
	}
	if err = tx.Commit(); err != nil {
		b.Fatal(err)
	}
	return m
}

func BenchmarkMemory(b *testing.B) {
	runMemoryBench(b, 10000)
}

func BenchmarkSingleOwnerArchive(b *testing.B) {
	runMemoryBench(b, 100000, true)
}

func BenchmarkLargeArchive(b *testing.B) {
	runMemoryBench(b, 100000)
}

func runMemoryBench(b *testing.B, size int, one ...bool) {
	m := benchmarkStore(b, size, one...)
	for _, tc := range []struct {
		name, query string
		list        bool
		count       int
	}{
		{"RareHan", "西湖龙井", false, 4},
		{"CommonHan", "喜欢燕麦咖啡", false, 4},
		{"NaturalQuestion", "我喜欢燕麦咖啡吗", false, 4},
		{"Mixed", "燕麦咖啡 西湖龙井", false, 4},
		{"OtherOwnerOnly", "晚上散步", false, 0},
		{"Recent", "", true, 100},
		{"Substring", "西湖龙井", true, min(size/250, 100)},
	} {
		b.Run(tc.name, func(b *testing.B) {
			b.ReportAllocs()
			us := make([]float64, 0, b.N)
			now := benchclock.New()
			b.ResetTimer()
			for range b.N {
				start := now()
				var got int
				var err error
				if tc.list {
					items, e := m.List("phone", tc.query)
					got, err = len(items), e
				} else {
					items, e := Recall(m.DB, "phone", tc.query)
					got, err = len(items), e
				}
				us = append(us, now()-start)
				if err != nil || got != tc.count {
					b.Fatalf("got %d matches, expected %d: %v", got, tc.count, err)
				}
			}
			b.StopTimer()
			slices.Sort(us)
			b.ReportMetric(us[(len(us)-1)/2], "p50-us")
			b.ReportMetric(us[(95*len(us)+99)/100-1], "p95-us")
			b.ReportMetric(us[(99*len(us)+99)/100-1], "p99-us")
		})
	}
}

// Measure the additional authorization probe for tag-only candidates. Body
// matches skip it. The archive has 10,000 unrelated records for the same owner.
func BenchmarkRecallLabels(b *testing.B) {
	store := benchmarkStore(b, 10000, true)
	p := defaults()
	p.Tags = []string{"晨起", "绿茶"}
	const body = "每天起床后泡一杯龙井。"
	if _, err := store.Save("phone", "", Edit{Text: body, Profile: &p}); err != nil {
		b.Fatal(err)
	}
	for _, tc := range []struct {
		name, word string
		count      int
	}{
		{"Matched", body, 2}, {"Unmatched", "没有这个标签的不同记录。", 0},
	} {
		b.Run(tc.name, func(b *testing.B) {
			b.ReportAllocs()
			us := make([]float64, 0, b.N)
			now := benchclock.New()
			b.ResetTimer()
			for range b.N {
				t0 := now()
				labels, err := RecallLabels(b.Context(), store.DB, "phone", tc.word, false)
				us = append(us, now()-t0)
				if err != nil || len(labels) != tc.count {
					b.Fatal(len(labels), err)
				}
			}
			b.StopTimer()
			slices.Sort(us)
			b.ReportMetric(us[(len(us)-1)/2], "p50-us")
			b.ReportMetric(us[(95*len(us)+99)/100-1], "p95-us")
		})
	}
}
