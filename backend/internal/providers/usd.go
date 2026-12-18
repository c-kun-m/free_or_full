package providers

import (
	"context"
	"encoding/json"
	"io"
	"strings"
	"unicode/utf8"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
)

func (c *Client) containsKey(answer string) bool {
	for _, key := range []string{c.openAIKey, c.geminiKey, c.deepSeekKey} {
		if key != "" && strings.Contains(answer, key) {
			return true
		}
	}
	return false
}

// One request, no previous turns, custom tools, service escalation or retry.
// A verified receipt survives an unusable answer or cancellation.
func (c *Client) usdText(ctx context.Context, in harness.Input, emit func(string) error) (harness.Usage, error) {
	var empty harness.Usage
	_, model, _ := strings.Cut(in.Model, "/")
	var endpoint string
	var body map[string]any
	var parse func([]byte, string) (harness.Usage, string, error)
	switch in.Model {
	case budget.GPTNano, budget.GPTMini:
		if c.openAIKey == "" {
			return empty, harness.ErrInvalid
		}
		endpoint = openAI
		body = map[string]any{"model": model, "input": in.Prompt, "store": false, "stream": false, "service_tier": "default", "max_output_tokens": meteredOutput, "reasoning": map[string]string{"effort": "low"}}
		parse = openReceipt
	case budget.GeminiLite:
		if c.geminiKey == "" {
			return empty, harness.ErrInvalid
		}
		endpoint = gemini + model + ":generateContent"
		body = map[string]any{
			"contents":         []any{map[string]any{"role": "user", "parts": []any{map[string]string{"text": in.Prompt}}}},
			"generationConfig": map[string]int{"maxOutputTokens": meteredOutput, "candidateCount": 1},
		}
		parse = googleReceipt
	default:
		return empty, harness.ErrInvalid
	}
	res, err := c.post(ctx, endpoint, body)
	if err != nil {
		return empty, err
	}
	defer res.Close()
	raw, err := io.ReadAll(io.LimitReader(res, maxReceiptBytes+1))
	if err != nil || len(raw) > maxReceiptBytes || !utf8.Valid(raw) {
		if ctx.Err() != nil {
			return empty, ctx.Err()
		}
		return empty, incomplete
	}
	usage, text, err := parse(raw, model)
	if ctx.Err() != nil {
		return usage, ctx.Err()
	}
	if err != nil {
		return usage, err
	}
	if usage.OutputTokens == 0 || strings.TrimSpace(text) == "" || len(text) > 64<<10 || c.containsKey(text) {
		return usage, incomplete
	}
	if err = emit(text); err != nil {
		return usage, err
	}
	return usage, ctx.Err()
}

func openReceipt(raw []byte, model string) (harness.Usage, string, error) {
	var r struct {
		Model, Status string
		Tier          string `json:"service_tier"`
		Error         json.RawMessage
		Usage         struct {
			Input   int64  `json:"input_tokens"`
			Output  *int64 `json:"output_tokens"`
			Total   int64  `json:"total_tokens"`
			Details struct {
				Reasoning int64 `json:"reasoning_tokens"`
			} `json:"output_tokens_details"`
		}
		Output []struct {
			Type, Role, Status string
			Content            []struct{ Type, Text string }
		}
	}
	var u harness.Usage
	if json.Unmarshal(raw, &r) != nil || r.Model != model || r.Tier != "default" || (r.Error != nil && string(r.Error) != "null") {
		return u, "", upstream
	}
	a := r.Usage
	if a.Input <= 0 || a.Input > 400000 || a.Output == nil || *a.Output < 0 || *a.Output > meteredOutput ||
		a.Total != a.Input+*a.Output || a.Details.Reasoning < 0 || a.Details.Reasoning > *a.Output {
		return u, "", upstream
	}
	var b strings.Builder
	messages := 0
	for _, part := range r.Output {
		switch part.Type {
		case "reasoning":
			// Never expose private reasoning or summaries.
		case "message":
			messages++
		default:
			// Non-text tools may have separate fees. Keep the reservation.
			return u, "", upstream
		}
	}
	u = harness.Usage{InputTokens: a.Input, OutputTokens: *a.Output}
	if r.Status != "completed" || messages != 1 {
		return u, "", incomplete
	}
	for _, part := range r.Output {
		if part.Type != "message" {
			continue
		}
		if part.Role != "assistant" || part.Status != "completed" {
			return u, "", incomplete
		}
		for _, item := range part.Content {
			if item.Type != "output_text" {
				return u, "", incomplete
			}
			b.WriteString(item.Text)
		}
	}
	return u, b.String(), nil
}

func googleReceipt(raw []byte, model string) (harness.Usage, string, error) {
	var r struct {
		ModelVersion  string
		Error         json.RawMessage
		UsageMetadata struct {
			PromptTokenCount, ThoughtsTokenCount, TotalTokenCount, ToolUsePromptTokenCount int64
			CandidatesTokenCount                                                           *int64
			ServiceTier                                                                    string
			CachedContentTokenCount                                                        int64
		}
		Candidates []struct {
			FinishReason      string
			GroundingMetadata json.RawMessage
			Content           struct {
				Role  string
				Parts []struct {
					Thought                                                       bool
					Text                                                          string
					FunctionCall, ExecutableCode, CodeExecutionResult, InlineData json.RawMessage
				}
			}
		}
	}
	var u harness.Usage
	if json.Unmarshal(raw, &r) != nil || r.ModelVersion != model || (r.Error != nil && string(r.Error) != "null") {
		return u, "", upstream
	}
	a := r.UsageMetadata
	switch strings.ToLower(a.ServiceTier) {
	case "", "unspecified", "standard":
	default:
		return u, "", upstream
	}
	if a.PromptTokenCount <= 0 || a.PromptTokenCount > 1<<20 || a.ToolUsePromptTokenCount != 0 ||
		a.CachedContentTokenCount < 0 || a.CachedContentTokenCount > a.PromptTokenCount ||
		a.CandidatesTokenCount == nil || *a.CandidatesTokenCount < 0 || *a.CandidatesTokenCount > 65536 ||
		a.ThoughtsTokenCount < 0 || a.ThoughtsTokenCount > 65536 || len(r.Candidates) > 1 {
		return u, "", upstream
	}
	out := *a.CandidatesTokenCount + a.ThoughtsTokenCount
	if out > 65536 || a.TotalTokenCount != a.PromptTokenCount+out {
		return u, "", upstream
	}
	var b strings.Builder
	for _, candidate := range r.Candidates {
		if candidate.GroundingMetadata != nil {
			return u, "", upstream
		}
		for _, item := range candidate.Content.Parts {
			if item.FunctionCall != nil || item.ExecutableCode != nil || item.CodeExecutionResult != nil || item.InlineData != nil {
				return u, "", upstream
			}
			if !item.Thought {
				b.WriteString(item.Text)
			}
		}
	}
	u = harness.Usage{InputTokens: a.PromptTokenCount, OutputTokens: out}
	if len(r.Candidates) != 1 || r.Candidates[0].FinishReason != "STOP" || r.Candidates[0].Content.Role != "model" || *a.CandidatesTokenCount == 0 {
		return u, "", incomplete
	}
	return u, b.String(), nil
}
