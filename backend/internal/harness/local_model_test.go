//go:build evalmodel

package harness

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/storage"
)

// This adapter exists only in the opt-in benchmark test binary. Synthetic
// prompts, an exact loopback destination, no system proxy, no redirects,
// no tools, no configured account or external model keys.
type localTrial struct {
	Port  int
	Key   string
	Seed  int
	Start time.Time
	First time.Duration
	Usage struct {
		Input  int `json:"prompt_tokens"`
		Output int `json:"completion_tokens"`
	}
	Finish       string
	Calls        int
	System       string
	MaxTokens    int
	ChoiceOnly   bool
	chartPNG     []byte
	extractChart bool
	streamDone   bool
}

// Reaching the declared token limit is a failed answer with valid evidence.
// Missing the end-of-stream event or a tool call is an infrastructure error.
func (m *localTrial) measured(status string, tools int) bool {
	return tools == 0 && m.Calls == 1 && m.streamDone && m.First > 0 &&
		((status == "succeeded" && m.Finish == "stop") || (status == "failed" && m.Finish == "length"))
}

func (m *localTrial) Generate(ctx context.Context, in Input, emit func(string) error) (Response, error) {
	m.Calls++
	if m.Calls != 1 || len(in.History) > 2 || in.ToolResult != "" || in.Model != "eval/local" {
		return Response{}, errors.New("unexpected context or extra call")
	}
	var messages []Message
	if m.System != "" {
		messages = append(messages, Message{Role: "system", Content: m.System})
	}
	messages = append(messages, in.History...)
	messages = append(messages, Message{Role: "user", Content: in.Prompt})
	fields := map[string]any{
		"model": "evaluation", "messages": messages,
		"temperature": 0.2, "seed": m.Seed, "max_tokens": m.MaxTokens,
		"stream": true, "stream_options": map[string]bool{"include_usage": true},
		"cache_prompt": false, "chat_template_kwargs": map[string]bool{"enable_thinking": false},
	}
	if m.ChoiceOnly {
		fields["grammar"] = "root ::= \"A\" | \"B\""
	}
	if m.extractChart {
		fields["grammar"] = chartGrammar
	}
	if len(m.chartPNG) > 0 {
		// Only the pinned chart fixture is added at the provider boundary.
		// Normal chat commands and persisted records contain no image input.
		if m.System != "" || len(in.History) > 0 || in.Prompt != chartPrompt(m.extractChart) || m.ChoiceOnly {
			return Response{}, errors.New("unexpected chart context")
		}
		fields["messages"] = []any{map[string]any{"role": "user", "content": []any{
			map[string]any{"type": "image_url", "image_url": map[string]string{
				"url": "data:image/png;base64," + base64.StdEncoding.EncodeToString(m.chartPNG)}},
			map[string]any{"type": "text", "text": in.Prompt},
		}}}
	}
	payload, err := json.Marshal(fields)
	if err != nil {
		return Response{}, err
	}
	url := fmt.Sprintf("http://127.0.0.1:%d/v1/chat/completions", m.Port)
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(payload))
	if err != nil {
		return Response{}, err
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Authorization", "Bearer "+m.Key)
	client := http.Client{
		Transport:     &http.Transport{DisableKeepAlives: true},
		Timeout:       110 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp, err := client.Do(request)
	if err != nil {
		return Response{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return Response{}, fmt.Errorf("local model status %d", resp.StatusCode)
	}
	scan := bufio.NewScanner(io.LimitReader(resp.Body, 4<<20))
	for scan.Scan() {
		data, ok := strings.CutPrefix(scan.Text(), "data:")
		if !ok {
			continue
		}
		data = strings.TrimSpace(data)
		if data == "[DONE]" {
			m.streamDone = true
			if m.Finish != "stop" || m.First == 0 {
				return Response{}, errors.New("incomplete model answer")
			}
			return Response{}, nil
		}
		var event struct {
			Choices []struct {
				Delta  struct{ Content string }
				Reason string `json:"finish_reason"`
			}
			Usage json.RawMessage
		}
		if err := json.Unmarshal([]byte(data), &event); err != nil {
			return Response{}, err
		}
		if len(event.Usage) > 0 {
			if err := json.Unmarshal(event.Usage, &m.Usage); err != nil {
				return Response{}, err
			}
		}
		for _, choice := range event.Choices {
			if choice.Reason != "" {
				m.Finish = choice.Reason
			}
			chunk := choice.Delta.Content
			if chunk != "" {
				if m.First == 0 && strings.TrimSpace(chunk) != "" {
					m.First = time.Since(m.Start)
				}
				if err := emit(chunk); err != nil {
					return Response{}, err
				}
			}
		}
	}
	if err := scan.Err(); err != nil {
		return Response{}, err
	}
	return Response{}, errors.New("missing final stream event")
}

func modelTrial(t *testing.T, seed int) *localTrial {
	t.Helper()
	port, err := strconv.Atoi(os.Getenv("PA_EVAL_PORT"))
	key := os.Getenv("PA_EVAL_SESSION")
	if err != nil || port < 1024 || port > 65535 || len(key) < 32 {
		t.Fatal("run with scripts/eval_agent.py and a local model")
	}
	return &localTrial{Port: port, Key: key, Seed: seed, MaxTokens: 768}
}

func TestEvaluationLocalReports(t *testing.T) {
	evaluateReports(t, "raw")
}

func TestEvaluationGuidedReports(t *testing.T) {
	evaluateReports(t, "guided")
}

func TestEvaluationCalculatedReports(t *testing.T) {
	evaluateReports(t, "calculated")
}

func TestEvaluationControlledReports(t *testing.T) {
	evaluateReports(t, "controlled")
}

func evaluateReports(t *testing.T, variant string) {
	var brief struct {
		Version, Material, Guide string
		Questions                []struct{ ID, Prompt string }
	}
	data, err := os.ReadFile("testdata/eval/brief.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &brief); err != nil || len(brief.Questions) != 2 {
		t.Fatal("invalid report fixture", err)
	}
	for round := 1; round <= 3; round++ {
		for _, q := range brief.Questions {
			t.Run(fmt.Sprintf("%s_%d", q.ID, round), func(t *testing.T) {
				m := modelTrial(t, 600+round)
				var provider Provider = m
				control := controlledBrief{model: m}
				if variant == "controlled" {
					provider = &control
					m.MaxTokens = 12
					m.ChoiceOnly = true
				}
				rt, _ := evaluationRuntime(t, provider, "eval/local")
				cmd := storage.Command{RequestID: q.ID, ModelID: "eval/local", Prompt: brief.Material + "\n\n" + q.Prompt}
				m.Start = time.Now()
				calculations := 0
				if variant == "guided" {
					cmd.Prompt += "\n" + brief.Guide
				}
				if variant == "calculated" {
					result, err := calculateBrief(brief.Material)
					if err != nil {
						t.Fatal(err)
					}
					calculations++
					cmd.Prompt += "\n程序按原表计算的指标与字段检查结果\n" + result + "\n" + brief.Guide
				}
				rec, err := rt.Submit("a", "chat", cmd)
				if err != nil {
					t.Fatal(err)
				}
				final := waitRecord(t, rt, rec.ID, 125*time.Second)
				elapsed := time.Since(m.Start)
				rt.Close() // includes waiting for the provider goroutine
				evalLog(t, map[string]any{
					"variant": variant, "calculator_calls": calculations + control.calculations, "recommendation": control.choice,
					"id": q.ID, "attempt": round, "seed": m.Seed, "fixture": brief.Version, "temperature": 0.2,
					"elapsed_ms": float64(elapsed.Microseconds()) / 1000, "first_ms": float64(m.First.Microseconds()) / 1000,
					"calls": m.Calls, "input_tokens": m.Usage.Input, "output_tokens": m.Usage.Output,
					"terminal": final.Status, "finish": m.Finish, "output": final.Output, "tools": len(final.TaskIDs),
				})
				if !m.measured(final.Status, len(final.TaskIDs)) {
					t.Error("model trial failed")
				}
			})
		}
	}
}
