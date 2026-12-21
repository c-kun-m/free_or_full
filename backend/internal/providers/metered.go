package providers

import (
	"context"
	"encoding/json"
	"io"
	"slices"
	"strings"
	"unicode/utf8"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/modelid"
)

// Keep the requested model and generation cap aligned with the budget ledger.
// https://api-docs.deepseek.com/api/create-chat-completion/
const (
	flashModel      = modelid.FlashName
	meteredOutput   = 1024
	maxReceiptBytes = 1 << 20
)

var _ harness.MeteredProvider = (*Client)(nil)

type receipt struct {
	Model   string
	Error   json.RawMessage
	Choices json.RawMessage
	Usage   struct {
		Prompt      int64            `json:"prompt_tokens"`
		Completion  *int64           `json:"completion_tokens"`
		Total       int64            `json:"total_tokens"`
		Hit         *int64           `json:"prompt_cache_hit_tokens"`
		Miss        *int64           `json:"prompt_cache_miss_tokens"`
		ServerTools map[string]int64 `json:"server_tool_use"`
	}
}

// Missing output usage cannot be treated as a zero-token completion. The
// input count includes cache hits so the ledger can settle at its ceiling rate.
func (r receipt) counts() (harness.Usage, bool) {
	return r.countsFor(flashModel, meteredOutput)
}

func (r receipt) countsFor(name string, limit int64) (harness.Usage, bool) {
	u := r.Usage
	if r.Model != name || (r.Error != nil && string(r.Error) != "null") ||
		u.Prompt <= 0 || u.Prompt > 1<<20 || u.Completion == nil || *u.Completion < 0 ||
		*u.Completion > limit || u.Total != u.Prompt+*u.Completion || len(u.ServerTools) != 0 {
		return harness.Usage{}, false
	}
	if u.Hit != nil || u.Miss != nil {
		if u.Hit == nil || u.Miss == nil || *u.Hit < 0 || *u.Miss < 0 || *u.Hit > u.Prompt || u.Prompt-*u.Hit != *u.Miss {
			return harness.Usage{}, false
		}
	}
	return harness.Usage{InputTokens: u.Prompt, OutputTokens: *u.Completion}, true
}

// GenerateMetered sends exactly one background prompt. Accounting and answer
// validity are separate: a truncated or discarded answer can still be billed.
func (c *Client) GenerateMetered(ctx context.Context, in harness.Input, emit func(string) error) (harness.Usage, error) {
	var unknown harness.Usage
	if !slices.Contains(c.models, in.Model) || len(in.Prompt) > 24000 || !utf8.ValidString(in.Prompt) ||
		in.ImageJPEG != nil || in.ToolResult != "" || len(in.History) != 0 || strings.TrimSpace(in.Prompt) == "" || emit == nil {
		return unknown, harness.ErrInvalid
	}
	if err := ctx.Err(); err != nil {
		return unknown, err
	}
	if in.Model != "deepseek/"+flashModel {
		return c.usdText(ctx, in, emit)
	}
	if c.deepSeekKey == "" {
		return unknown, harness.ErrInvalid
	}
	res, err := c.post(ctx, deepSeek, map[string]any{
		"model":      flashModel,
		"messages":   []harness.Message{{Role: "user", Content: in.Prompt}},
		"stream":     false,
		"max_tokens": meteredOutput,
		"thinking":   map[string]string{"type": "disabled"},
	})
	if err != nil {
		return unknown, err
	}
	defer res.Close()
	raw, err := io.ReadAll(io.LimitReader(res, maxReceiptBytes+1))
	var r receipt
	if err != nil || len(raw) > maxReceiptBytes || !utf8.Valid(raw) || json.Unmarshal(raw, &r) != nil {
		if ctx.Err() != nil {
			return unknown, ctx.Err()
		}
		return unknown, incomplete
	}
	usage, ok := r.counts()
	if err = ctx.Err(); err != nil {
		return usage, err
	}
	if !ok {
		return unknown, upstream
	}
	var choices []struct {
		Finish  string `json:"finish_reason"`
		Message struct {
			Role      string
			Content   string
			ToolCalls []json.RawMessage `json:"tool_calls"`
		}
	}
	if usage.OutputTokens == 0 || json.Unmarshal(r.Choices, &choices) != nil || len(choices) != 1 || choices[0].Finish != "stop" {
		return usage, incomplete
	}
	msg := choices[0].Message
	if (msg.Role != "" && msg.Role != "assistant") || len(msg.ToolCalls) != 0 || strings.TrimSpace(msg.Content) == "" ||
		len(msg.Content) > 64<<10 || c.containsKey(msg.Content) {
		return usage, incomplete
	}
	if err = emit(msg.Content); err != nil {
		return usage, err
	}
	return usage, ctx.Err()
}
