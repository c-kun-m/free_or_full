package providers

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"math"
	"strings"
	"unicode/utf8"

	"phoneassistant/internal/harness"
)

// This name is never added to the chat or background model pickers.
func (c *Client) ConfigureEmbedding(name string) error {
	name = strings.TrimSpace(name)
	lower := strings.ToLower(name)
	if name == "" || !localName.MatchString(name) || strings.Contains(lower, "cloud") ||
		strings.Contains(name, "..") || strings.HasPrefix(lower, "sk-") {
		return errors.New("--ollama-embedding requires a single local model name")
	}
	c.embedding = name
	return nil
}

func (c *Client) EmbeddingModel() string {
	if c.embedding == "" {
		return ""
	}
	return "ollama/" + c.embedding
}

// EmbedLocal sends one bounded batch to a trusted offline daemon. Never use a
// cloud fallback. The caller owns the timeout and rechecks note eligibility.
func (c *Client) EmbedLocal(ctx context.Context, texts []string, stillEligible func() bool) ([][]float64, error) {
	if len(texts) < 2 {
		return nil, harness.ErrInvalid
	}
	return c.embedBatch(ctx, texts, stillEligible)
}

func (c *Client) embedBatch(ctx context.Context, texts []string, stillEligible func() bool) ([][]float64, error) {
	if c.embedding == "" || len(texts) == 0 || len(texts) > 17 {
		return nil, harness.ErrInvalid
	}
	total := 0
	for _, s := range texts {
		if !utf8.ValidString(s) || strings.TrimSpace(s) == "" || len(s) > 3072 {
			return nil, harness.ErrInvalid
		}
		total += len(s)
	}
	if total > 24<<10 {
		return nil, harness.ErrInvalid
	}
	if err := c.checkLocal(ctx, c.embedding, "embedding"); err != nil {
		return nil, err
	}
	if stillEligible == nil {
		return nil, harness.ErrConflict
	}
	body, err := c.postChecked(ctx, local+"embed", map[string]any{"model": c.embedding, "input": texts, "truncate": false}, stillEligible)
	if err != nil {
		return nil, err
	}
	defer body.Close()
	// Cap both bytes and post-decode dimensionality. Reject all partial
	// batches, unknown model swaps, or degenerate vectors before scoring.
	data, err := io.ReadAll(io.LimitReader(body, (2<<20)+1))
	if err != nil || len(data) > 2<<20 {
		return nil, upstream
	}
	var result struct {
		Model   string      `json:"model"`
		Vectors [][]float64 `json:"embeddings"`
		Error   string      `json:"error"`
	}
	if json.Unmarshal(data, &result) != nil || result.Model != c.embedding || result.Error != "" ||
		len(result.Vectors) != len(texts) {
		return nil, upstream
	}
	dimension := len(result.Vectors[0])
	if dimension < 2 || dimension > 4096 {
		return nil, upstream
	}
	for _, values := range result.Vectors {
		if len(values) != dimension {
			return nil, upstream
		}
		norm := 0.0
		for _, v := range values {
			norm += v * v
		}
		if norm <= 1e-14 || math.IsInf(norm, 0) || math.IsNaN(norm) {
			return nil, upstream
		}
		scale := math.Sqrt(norm)
		for i := range values {
			values[i] /= scale
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return result.Vectors, nil
}
