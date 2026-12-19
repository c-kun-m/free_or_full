//go:build evalmodel

package harness

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/storage"
)

// This is an isolated capability probe. The synthetic image is added only
// inside localTrial. It does not give the shipped chat endpoint image support.
func TestEvaluationLocalChart(t *testing.T) {
	for round := 1; round <= 3; round++ {
		for _, v := range []string{"pixels", "transcript", "pixels_extract", "transcript_extract"} {
			// The hidden case comes first. Each request has a fresh runtime, an
			// independent conversation, no tools, no history and no prompt cache.
			for i := len(charts) - 1; i >= 0; i-- {
				p := charts[i]
				t.Run(fmt.Sprintf("%s_%s_%d", p.id, v, round), func(t *testing.T) {
					m := modelTrial(t, 600+round)
					m.MaxTokens = 384
					m.extractChart = strings.HasSuffix(v, "_extract")
					if m.extractChart {
						m.MaxTokens = 32
					}
					prompt := chartPrompt(m.extractChart)
					if strings.HasPrefix(v, "pixels") {
						m.chartPNG = p.read(t)
					} else {
						prompt += "\n\n" + p.transcript
					}
					rt, _ := evaluationRuntime(t, m, "eval/local")
					m.Start = time.Now()
					rec, err := rt.Submit("a", "chat", storage.Command{RequestID: "probe", ModelID: "eval/local", Prompt: prompt})
					if err != nil {
						t.Fatal(err)
					}
					end := waitRecord(t, rt, rec.ID, 125*time.Second)
					rt.Close()
					output, extraction, usable := end.Output, "", true
					if m.extractChart {
						extraction = output
						output, usable = describeChart(extraction)
					}
					elapsed := time.Since(m.Start)
					evalLog(t, map[string]any{
						"id": p.id, "variant": v, "seed": m.Seed, "attempt": round, "temperature": 0.2,
						"image_bytes": len(m.chartPNG), "calls": m.Calls, "input_tokens": m.Usage.Input, "output_tokens": m.Usage.Output,
						"first_ms": float64(m.First.Microseconds()) / 1000, "elapsed_ms": float64(elapsed.Microseconds()) / 1000,
						"terminal": end.Status, "finish": m.Finish, "output": output, "tools": len(end.TaskIDs),
						"extraction": extraction, "usable": usable,
					})
					if !m.measured(end.Status, len(end.TaskIDs)) {
						t.Error("model trial failed")
					}
				})
			}
		}
	}
}
