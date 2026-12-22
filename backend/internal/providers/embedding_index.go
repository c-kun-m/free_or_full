package providers

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"strings"

	"phoneassistant/internal/retrieval"
)

// Explicitly enabling indexed search is separate from configuring the
// legacy one-turn reranker. A mutable Ollama tag is not a vector-space ID.
func (c *Client) ModelsForIndex() retrieval.Models {
	return retrieval.Models{Vector: c.EmbeddingModel()}
}

func modelTag(name string) string {
	part := name[strings.LastIndexByte(name, '/')+1:]
	if name != "" && !strings.Contains(part, ":") {
		return name + ":latest"
	}
	return name
}

func (c *Client) Revision(ctx context.Context) (string, error) {
	if c.embedding == "" {
		return "", retrieval.ErrUnavailable
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, local+"tags", nil)
	if err != nil {
		return "", retrieval.ErrUnavailable
	}
	res, err := c.http.Do(req)
	if err != nil {
		return "", retrieval.ErrUnavailable
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return "", retrieval.ErrUnavailable
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, (1<<20)+1))
	var index struct {
		Models []struct {
			Name   string `json:"name"`
			Model  string `json:"model"`
			Digest string `json:"digest"`
			Host   string `json:"remote_host"`
			Remote string `json:"remote_model"`
		} `json:"models"`
	}
	if err != nil || len(data) > 1<<20 || json.Unmarshal(data, &index) != nil {
		return "", retrieval.ErrUnavailable
	}
	var rev string
	want := modelTag(c.embedding)
	for _, m := range index.Models {
		if modelTag(m.Name) != want && modelTag(m.Model) != want {
			continue
		}
		if rev != "" || m.Host != "" || m.Remote != "" || m.Name != "" && modelTag(m.Name) != want || m.Model != "" && modelTag(m.Model) != want {
			return "", retrieval.ErrUnavailable
		}
		rev = strings.TrimPrefix(m.Digest, "sha256:")
		if _, err := hex.DecodeString(rev); len(rev) != 64 || err != nil {
			return "", retrieval.ErrUnavailable
		}
	}
	if rev == "" || ctx.Err() != nil {
		return "", retrieval.ErrUnavailable
	}
	return strings.ToLower(rev), nil
}

// Validate both sides of the request. An updated tag, failed local capability
// check or missing digest never mixes a new query with an old vector space.
func (c *Client) Encode(ctx context.Context, revision string, texts []string, allowed func() bool) ([][]float64, error) {
	if !retrieval.ValidBatch(texts) || allowed == nil || revision == "" {
		return nil, retrieval.ErrUnavailable
	}
	if rev, err := c.Revision(ctx); err != nil || rev != revision {
		return nil, retrieval.ErrUnavailable
	}
	blocked := false
	vec, err := c.embedBatch(ctx, texts, func() bool {
		blocked = !allowed()
		return !blocked
	})
	if blocked {
		return nil, retrieval.ErrChanged
	}
	if err != nil {
		return nil, err
	}
	if rev, err := c.Revision(ctx); err != nil || rev != revision {
		return nil, retrieval.ErrUnavailable
	}
	return vec, nil
}
