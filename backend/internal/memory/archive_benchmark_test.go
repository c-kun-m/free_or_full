package memory

import (
	"slices"
	"testing"

	"phoneassistant/internal/benchclock"
)

// A short query and a natural full prompt often refer to the same intent.
// Seed once, exclude setup, and report the number of returned candidates
// to distinguish a cheap refusal from useful work.
func BenchmarkArchiveQuestions(b *testing.B) {
	store := benchmarkStore(b, 100000, true)
	const instruction = "只答简短结论。记录中找不到答案时只说不知道。"
	for _, tc := range []struct {
		name, query string
		pool        bool
	}{
		{"RecallOneID", "记录 7315", false},
		{"RecallPairIDs", "燕麦咖啡 2906 8034", false},
		{"RecallIDAndRare", "记录 7315 西湖龙井", false},
		{"RecallMixed", "记录 西湖龙井", false},
		{"RecallLongMixed", "我喜欢的早餐里有西湖龙井吗？" + instruction, false},
		{"RecallLongCommon", "我早餐喜欢燕麦咖啡吗？" + instruction, false},
		{"PoolRare", "西湖龙井", true},
		{"PoolLongMixed", "我喜欢的早餐里有西湖龙井吗？" + instruction, true},
		{"PoolLongCommon", "我早餐喜欢燕麦咖啡吗？" + instruction, true},
	} {
		b.Run(tc.name, func(b *testing.B) {
			timer := benchclock.New()
			times := make([]float64, 0, b.N)
			var count int
			b.ReportAllocs()
			b.ResetTimer()
			for i := range b.N {
				var n int
				start := timer()
				if tc.pool {
					got, err := RankingPool(b.Context(), store.DB, "phone", tc.query)
					if err != nil || len(got) > 16 {
						b.Fatalf("%d candidates, %v", len(got), err)
					}
					n = len(got)
				} else {
					got, err := RecallLocal(store.DB, "phone", tc.query)
					if err != nil || len(got) != 4 {
						b.Fatalf("%d recalled, %v", len(got), err)
					}
					n = len(got)
				}
				times = append(times, timer()-start)
				if i > 0 && count != n {
					b.Fatal("unstable result size")
				}
				count = n
			}
			b.StopTimer()
			slices.Sort(times)
			b.ReportMetric(float64(count), "notes")
			b.ReportMetric(times[(b.N-1)/2], "p50-us")
			b.ReportMetric(times[(95*b.N-1)/100], "p95-us")
		})
	}
}
