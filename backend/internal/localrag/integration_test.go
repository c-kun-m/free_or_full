//go:build evalmodel

package localrag

import (
	"context"
	"encoding/json"
	"errors"
	"math"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/benchclock"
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
// a cancellation during a real CPU batch and the next query, not just an
// already cancelled context or the test executable's direct child.
func TestInstalledCancellationAndRecovery(t *testing.T) {
	dir := os.Getenv("PA_RAG_DIR")
	if dir == "" {
		t.Skip("requires the optional verified local installation")
	}
	rounds := 1
	if opt := os.Getenv("PA_RAG_CANCEL_ROUNDS"); opt != "" {
		n, err := strconv.Atoi(opt)
		if err != nil || n < 1 || n > 16 {
			t.Fatal("expected 1 to 16 cancel rounds")
		}
		rounds = n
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
	next := func(ctx context.Context, allowed func() bool) ([]float64, error) {
		return model.ScorePairs(ctx, rev, "困了喝什么？", []string{"我困了会买一杯咖啡提神。", "雨天可以借伞。"}, allowed)
	}
	reference, err := next(t.Context(), func() bool { return true })
	if err != nil || len(reference) != 2 || reference[0] <= reference[1] {
		t.Fatal("invalid reference answer", err)
	}
	clock := benchclock.New()
	// Alternate 1 forced replacement (control) and 5 soft interrupts.
	// Only the test changes the control's capability before a request.
	for i := range rounds * 6 {
		hard := i%6 == 0
		before := model.child
		if !before.interruptible {
			t.Fatal("missing cancellation support")
		}
		if hard {
			before.interruptible = false
		}
		ctx, cancel := context.WithCancel(t.Context())
		attempts := 0
		sent := make(chan float64, 1)
		started := clock()
		allowed := func() bool {
			attempts++
			time.AfterFunc(8*time.Millisecond, func() { sent <- clock(); cancel() })
			return true
		}
		kind := "rerank"
		if i%6 == 2 || i%6 == 4 {
			kind = "embed"
			_, err = model.Encode(ctx, rev, append(slices.Clone(docs), docs...), allowed)
		} else {
			_, err = model.ScorePairs(ctx, rev, "清晨去哪里散步？", docs, allowed)
		}
		returned := clock()
		cancel()
		if attempts != 1 || !errors.Is(err, context.Canceled) {
			t.Fatalf("expected exactly one in-flight cancellation, got attempts=%d err=%v", attempts, err)
		}
		cancelled := <-sent
		limited, stop := context.WithTimeout(t.Context(), 25*time.Second)
		scores, err := next(limited, func() bool { attempts++; return true })
		recovered := clock()
		stop()
		if err != nil || attempts != 2 || !slices.Equal(scores, reference) {
			t.Fatal("unexpected retry or stale response", err, attempts)
		}
		if (model.child != before) != hard || returned-cancelled > 750e3 {
			t.Fatal("unexpected worker replacement or slow interrupt")
		}
		event, err := json.Marshal(map[string]any{"id": "interruption", "n": i, "work": kind, "replaced": hard,
			"calls": attempts, "equal": true, "revision": rev, "dispatch_ms": (cancelled - started) / 1e3,
			"release_ms": (returned - cancelled) / 1e3, "resume_ms": (recovered - returned) / 1e3})
		if err != nil {
			t.Fatal(err)
		}
		t.Log("PA_EVAL " + string(event))
	}
}
