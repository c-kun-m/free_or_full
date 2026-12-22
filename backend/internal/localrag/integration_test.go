//go:build evalmodel

package localrag

import (
	"context"
	"errors"
	"math"
	"os"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/retrieval"
)

func TestInstalledWorker(t *testing.T) {
	dir := os.Getenv("PA_RAG_DIR")
	if dir == "" {
		t.Skip("requires the optional verified local installation")
	}
	start := time.Now()
	model, err := Open(t.Context(), dir)
	if err != nil {
		t.Fatal(err)
	}
	defer model.Close()
	t.Log("worker startup", time.Since(start))
	rev, _ := model.Revision(t.Context())
	allowed := func() bool { return true }
	docs := []string{"下班后想提神我会买一杯咖啡。", "前台可以领取备用门卡。"}
	query := "困了会喝什么？"
	inputs := append([]string{retrieval.QueryInput(model.ModelsForIndex().Vector, query)}, docs...)
	for range 2 {
		now := time.Now()
		v, err := retrieval.EncodeBatch(t.Context(), model, rev, inputs, allowed)
		if err != nil || len(v) != 3 {
			t.Fatal("embed", err)
		}
		ab, _ := retrieval.Similarity(v[0], v[1])
		ac, _ := retrieval.Similarity(v[0], v[2])
		if ab <= ac {
			t.Fatal("unexpected embedding order", ab, ac)
		}
		pairs, err := model.ScorePairs(t.Context(), rev, query, docs, allowed)
		if err != nil || len(pairs) != 2 || pairs[0] <= pairs[1] {
			t.Fatal("rerank", err, pairs)
		}
		t.Logf("embed and score %v, similarity %.3f / %.3f, logits %.3f / %.3f", time.Since(now), ab, ac, pairs[0], pairs[1])
	}
	// The local int8 model dynamically quantizes activations. Compare a
	// mixed batch to its two exact sub-batches after restoring positions.
	long := strings.Repeat("秋季城市展览开放，游客请排队进入。", 11)
	short := []string{"坐公交车上班。", "加班时喝茶。", "要提神，我会买咖啡。", "请走西门。"}
	small, err := model.ScorePairs(t.Context(), rev, query, short, allowed)
	if err != nil {
		t.Fatal(err)
	}
	large, err := model.ScorePairs(t.Context(), rev, query, []string{long}, allowed)
	if err != nil {
		t.Fatal(err)
	}
	mixed, err := model.ScorePairs(t.Context(), rev, query, []string{short[0], short[1], long, short[2], short[3]}, allowed)
	if err != nil {
		t.Fatal(err)
	}
	for n, score := range []float64{small[0], small[1], large[0], small[2], small[3]} {
		if math.IsNaN(mixed[n]) || math.Abs(score-mixed[n]) > 1e-3 {
			t.Fatalf("wrong mixed batch order at %d: %.5f vs %.5f", n, mixed[n], score)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err = model.Encode(ctx, rev, docs, allowed); err == nil {
		t.Fatal("ignored cancellation")
	}
}

// A virtual environment may include a launcher in front of Python. Exercise
// cancellation during a real CPU batch and the asynchronous restart, not
// just an already cancelled context or the test binary's direct child.
func TestInstalledCancellationAndRecovery(t *testing.T) {
	dir := os.Getenv("PA_RAG_DIR")
	if dir == "" {
		t.Skip("requires the optional verified local installation")
	}
	model, err := Open(t.Context(), dir)
	if err != nil {
		t.Fatal(err)
	}
	defer model.Close()
	rev, _ := model.Revision(t.Context())
	docs := make([]string, retrieval.PairLimit)
	for i := range docs {
		docs[i] = strings.Repeat("河岸公园晨间开放，访客从西门进入。", 14)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	attempts := 0
	sent := make(chan time.Time, 1)
	started := time.Now()
	_, err = model.ScorePairs(ctx, rev, "清晨去哪里散步？", docs, func() bool {
		attempts++
		time.AfterFunc(15*time.Millisecond, func() { sent <- time.Now(); cancel() })
		return true
	})
	if attempts != 1 || !errors.Is(err, context.Canceled) {
		t.Fatalf("expected exactly one in-flight cancellation, got attempts=%d err=%v", attempts, err)
	}
	elapsed := time.Since(started)
	interrupt := time.Since(<-sent)
	t.Log("dispatch to cancellation return", elapsed, "cancel to return", interrupt)
	limited, stop := context.WithTimeout(t.Context(), 25*time.Second)
	defer stop()
	scores, err := model.ScorePairs(limited, rev, "困了喝什么？", []string{"我困了会买一杯咖啡提神。", "雨天可以借伞。"}, func() bool {
		attempts++
		return true
	})
	if err != nil || attempts != 2 || len(scores) != 2 || scores[0] <= scores[1] {
		t.Fatal("recovery failed", err, attempts, scores)
	}
	t.Log("recovered after", time.Since(started)-elapsed)
	if interrupt > 750*time.Millisecond {
		t.Fatal("worker failed to release the caller promptly")
	}
}
