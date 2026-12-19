//go:build evalmodel && evalsemantic

package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/memory"
)

type vectorClient struct {
	url, key string
	client   *http.Client
}

func newVectorClient(t *testing.T) *vectorClient {
	t.Helper()
	port, err := strconv.Atoi(os.Getenv("PA_EVAL_VECTOR_PORT"))
	key := os.Getenv("PA_EVAL_VECTOR_SESSION")
	if err != nil || port < 1024 || port > 65535 || len(key) < 32 || os.Getenv("PA_EVAL_PORT") == strconv.Itoa(port) {
		t.Fatal("use the two isolated servers in scripts/eval_semantic.py")
	}
	client := &http.Client{
		Timeout:       45 * time.Second,
		Transport:     &http.Transport{MaxIdleConnsPerHost: 1},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	t.Cleanup(client.CloseIdleConnections)
	return &vectorClient{fmt.Sprintf("http://127.0.0.1:%d/v1/embeddings", port), key, client}
}

// One text per request makes query latency separable from preparing candidate
// vectors. No model-generated URL, token, scoring ID or label is accepted.
func (v *vectorClient) embed(ctx context.Context, text string) ([]float64, int, error) {
	if len(text) == 0 || len(text) > 8192 {
		return nil, 0, errors.New("unexpected input length")
	}
	body, err := json.Marshal(map[string]any{"model": "evaluation", "input": text, "encoding_format": "float"})
	if err != nil {
		return nil, 0, err
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, v.url, bytes.NewReader(body))
	if err != nil {
		return nil, 0, err
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Authorization", "Bearer "+v.key)
	res, err := v.client.Do(request)
	if err != nil {
		return nil, 0, err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return nil, 0, fmt.Errorf("embedding service returned %d", res.StatusCode)
	}
	var event struct {
		Data  []struct{ Embedding []float64 }
		Usage struct {
			Input int `json:"prompt_tokens"`
		}
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, 512*1024))
	if err != nil || json.Unmarshal(data, &event) != nil || len(event.Data) != 1 || event.Usage.Input < 1 {
		return nil, 0, errors.New("invalid embedding response")
	}
	vector := event.Data[0].Embedding
	if len(vector) < 32 || len(vector) > 8192 {
		return nil, 0, errors.New("embedding dimension out of range")
	}
	norm := 0.0
	for _, x := range vector {
		norm += x * x
	}
	if norm < 1e-14 || math.IsInf(norm, 0) || math.IsNaN(norm) {
		return nil, 0, errors.New("invalid norm")
	}
	for i := range vector {
		vector[i] /= math.Sqrt(norm)
	}
	return vector, event.Usage.Input, nil
}

type denseRow struct {
	body   string
	vector []float64
	score  float64
}

// Pure ranking probe. Deliberately no minimum similarity or tuning on the
// answer key: all nonempty eligible pools return at most two distinct snippets.
func rankBySimilarity(rows []denseRow, query []float64) error {
	for i := range rows {
		if len(query) != len(rows[i].vector) {
			return errors.New("embedding size changed")
		}
		score := 0.0
		for j, q := range query {
			score += q * rows[i].vector[j]
		}
		rows[i].score = score
	}
	slices.SortStableFunc(rows, func(a, b denseRow) int {
		if a.score > b.score {
			return -1
		}
		if b.score > a.score {
			return 1
		}
		return 0
	})
	return nil
}

func emptyRetrieval(route string) map[string]any {
	return map[string]any{"route": route, "pool": 0, "documents": 0, "document_tokens": 0, "query_tokens": 0, "prepare_ms": 0.0, "online_ms": 0.0, "calls": 0}
}

func (v *vectorClient) selectEvidence(t *testing.T, store *memory.Store, query, history string, temporary bool, check func([]string)) ([]string, map[string]any) {
	return v.selectFrom(t, store, query, history, temporary, check, nil)
}

func (v *vectorClient) selectFrom(t *testing.T, store *memory.Store, query, history string, temporary bool, check func([]string), fallback []string) ([]string, map[string]any) {
	t.Helper()
	if temporary {
		return nil, emptyRetrieval("bypass")
	}
	stats := emptyRetrieval("dense")
	start := time.Now()
	eligible := func() ([]string, error) {
		if fallback != nil {
			return memory.EvaluationMatching(store.DB, "a", query)
		}
		return memory.EvaluationRecent(store.DB, "a")
	}
	pool, err := eligible()
	if err != nil {
		t.Fatal(err)
	}
	if fallback != nil {
		// Never replace a lexical result with an unrelated pool. First require
		// that the expanded search covers all snippets B3 intended to send.
		covered := true
		for _, snippet := range fallback {
			if !slices.ContainsFunc(pool, func(body string) bool { return strings.Contains(body, snippet) }) {
				covered = false
				break
			}
		}
		stats["matching_count"] = len(pool)
		stats["covers_lexical"] = covered
		if !covered || len(pool) <= len(fallback) {
			stats["route"] = "lexical"
			stats["online_ms"] = float64(time.Since(start).Microseconds()) / 1000
			return fallback, stats
		}
	}
	check(pool)
	stats["pool"] = len(pool)
	if len(pool) == 0 {
		stats["online_ms"] = float64(time.Since(start).Microseconds()) / 1000
		return nil, stats
	}
	var docs []denseRow
	tokens := 0
	for _, s := range pool {
		if slices.ContainsFunc(docs, func(r denseRow) bool { return r.body == s }) {
			continue
		}
		vec, n, err := v.embed(t.Context(), s)
		if err != nil {
			t.Fatal(err)
		}
		tokens += n
		docs = append(docs, denseRow{body: s, vector: vec})
	}
	stats["documents"] = len(docs)
	stats["document_tokens"] = tokens
	stats["prepare_ms"] = float64(time.Since(start).Microseconds()) / 1000
	start = time.Now()
	instruction := "Instruct: Given the user's current question, retrieve personal notes that directly answer it.\nQuery: "
	text := query
	if history != "" {
		text = history + "\n" + query
	}
	q, n, err := v.embed(t.Context(), instruction+text)
	if err != nil {
		t.Fatal(err)
	}
	stats["query_tokens"] = n
	stats["calls"] = len(docs) + 1
	if err = rankBySimilarity(docs, q); err != nil {
		t.Fatal(err)
	}
	current, err := eligible()
	if err != nil || !slices.Equal(pool, current) {
		t.Fatal("eligible pool changed")
	}
	var sent []string
	var scores []float64
	for _, r := range docs {
		part := memory.EvaluationExcerpt(r.body, query)
		if strings.TrimSpace(part) == "" || slices.Contains(sent, part) {
			continue
		}
		scores = append(scores, math.Round(r.score*1e6)/1e6)
		sent = append(sent, part)
		if len(sent) == 2 {
			break
		}
	}
	stats["scores"] = scores
	stats["online_ms"] = float64(time.Since(start).Microseconds()) / 1000
	return sent, stats
}

// The gate only sees the number of snippets B3 would send. It has no access
// to the answer, topic identifier or evidence labels. The full cost of the
// lexical path is counted even when dense ranking replaces its output.
func onCrowding(dense evalReranker) evalReranker {
	return useIfFull(func([]string) evalReranker { return dense })
}

func useIfFull(selectFor func([]string) evalReranker) evalReranker {
	return func(t *testing.T, store *memory.Store, query, history string, temporary bool, check func([]string)) ([]string, map[string]any) {
		t.Helper()
		if temporary {
			return nil, emptyRetrieval("bypass")
		}
		start := time.Now()
		_, selected, err := measuredRecall("B3", query, history, false, func(q string) ([]string, error) {
			return memory.Recall(store.DB, "a", q)
		})
		if err != nil || len(selected) > 4 {
			t.Fatal("unexpected lexical retrieval", err)
		}
		ms := float64(time.Since(start).Microseconds()) / 1000
		sent, stats := selected, emptyRetrieval("lexical")
		if len(selected) == 4 {
			sent, stats = selectFor(selected)(t, store, query, history, false, check)
		}
		stats["lexical_count"], stats["lexical_ms"] = len(selected), ms
		stats["online_ms"] = stats["online_ms"].(float64) + ms
		return sent, stats
	}
}

func TestEvaluationSemantic(t *testing.T) {
	runSemanticMatrix(t, "C", newVectorClient(t).selectEvidence)
}

func TestEvaluationRouted(t *testing.T) {
	runSemanticMatrix(t, "D", onCrowding(newVectorClient(t).selectEvidence))
}

func runSemanticMatrix(t *testing.T, variant string, selectNotes evalReranker) {
	t.Helper()
	run := func(c memoryCase, split string) {
		t.Run(c.ID+"_"+split, func(t *testing.T) { runLocalMemoryWith(t, c, split, variant, selectNotes) })
	}
	for _, split := range []string{"dev", "holdout"} {
		for _, c := range readMemoryCases(t, split) {
			run(c, split)
		}
	}
	for i, topic := range overlapTopics {
		for _, n := range []int{1, 4} {
			run(collisionQuestion(i, topic, n), fmt.Sprintf("newer%d", n))
		}
	}
}

func TestSemanticGateOnlyEncodesOnFullSelection(t *testing.T) {
	triggered := 0
	gate := onCrowding(func(t *testing.T, _ *memory.Store, _, _ string, temporary bool, _ func([]string)) ([]string, map[string]any) {
		triggered++
		if temporary {
			t.Fatal("temporary context routed")
		}
		return []string{"ranked"}, emptyRetrieval("dense")
	})
	if sent, meta := gate(t, nil, "", "", true, nil); len(sent) != 0 || meta["route"] != "bypass" || triggered != 0 {
		t.Fatal("temporary access", meta)
	}
	for n := 1; n <= 4; n++ {
		c := collisionQuestion(0, overlapTopics[0], n)
		_, store := evaluationRuntime(t, &retrievalProbe{}, "eval/local")
		seedMemoryCase(t, store, c)
		sent, meta := gate(t, store, c.Query, "", false, nil)
		if n < 3 {
			if triggered != 0 || len(sent) != n+1 || meta["route"] != "lexical" {
				t.Fatal("unexpected encoding", n, meta)
			}
		} else if triggered != n-2 || !slices.Equal(sent, []string{"ranked"}) || meta["lexical_count"] != 4 || meta["route"] != "dense" {
			t.Fatal("expected dense fallback", n, meta)
		}
	}
}

func TestSemanticSortIsStable(t *testing.T) {
	rows := []denseRow{{"left", []float64{0, 1}, 0}, {"right", []float64{0, -1}, 0}, {"first", []float64{1, 0}, 0}}
	if err := rankBySimilarity(rows, []float64{1, 0}); err != nil || rows[0].body != "first" || rows[1].body != "left" || rows[2].body != "right" {
		t.Fatal("ranking", err)
	}
	if err := rankBySimilarity(rows, []float64{1}); err == nil {
		t.Fatal("mixed dimensions")
	}
}

func TestSemanticPoolHonorsScopeBeforeEncoding(t *testing.T) {
	for _, split := range []string{"dev", "holdout"} {
		for _, c := range readMemoryCases(t, split) {
			t.Run(c.ID, func(t *testing.T) {
				_, store := evaluationRuntime(t, &retrievalProbe{}, "eval/local")
				seedMemoryCase(t, store, c)
				if c.Temporary {
					selected, counters := (*vectorClient)(nil).selectEvidence(t, store, c.Query, c.History, true, nil)
					if len(selected) != 0 || counters["calls"] != 0 {
						t.Fatal("unexpected temporary lookup")
					}
					return
				}
				pool, err := memory.EvaluationRecent(store.DB, "a")
				if err != nil || len(pool) > 16 {
					t.Fatal("bad candidate pool", err)
				}
				observeSpans(t, c, pool, false)
				if len(c.Needs) > 0 && len(pool) == 0 {
					t.Fatal("empty positive control")
				}
			})
		}
	}
}
