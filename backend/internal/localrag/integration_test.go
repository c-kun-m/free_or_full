//go:build evalmodel

package localrag

import (
	"context"
	"os"
	"phoneassistant/internal/retrieval"
	"testing"
	"time"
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
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err = model.Encode(ctx, rev, docs, allowed); err == nil {
		t.Fatal("ignored cancellation")
	}
}
