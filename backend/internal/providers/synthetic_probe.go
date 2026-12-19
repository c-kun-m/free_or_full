//go:build evalmodel

package providers

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"
)

// SyntheticProbe observes a single benchmark question. It is absent from
// desktop builds. It never changes the request, response, timeout or model.
type SyntheticProbe struct {
	transport   http.RoundTripper
	chat, rank  string
	singleQuery bool // Only for a fixed, synthetic in-memory index.
	mu          sync.Mutex
	data        TrialData
}

type TrialData struct {
	Chat      *TrialCall `json:"chat"`
	Rank      *TrialCall `json:"rank"`
	Evidence  []string   `json:"evidence"`
	JPEGBytes int        `json:"jpeg_bytes"`
	Invalid   bool       `json:"invalid"`
}

// Receipt fields are pointers. A missing receipt (e.g. a timeout) must
// not be counted as a free call.
type TrialCall struct {
	Count     int     `json:"count"`
	ElapsedMS float64 `json:"elapsed_ms"`
	Input     *int    `json:"input_tokens"`
	Output    *int    `json:"output_tokens,omitempty"`
	Cached    *int    `json:"cached_input_tokens,omitempty"`
	Done      string  `json:"finish,omitempty"`
}

func (c *Client) ObserveSyntheticTrial() (*SyntheticProbe, error) {
	if len(c.models) != 1 || !strings.HasPrefix(c.models[0], "ollama/") || c.openAIKey != "" || c.deepSeekKey != "" || c.geminiKey != "" {
		return nil, errors.New("one explicitly selected local model required")
	}
	probe := &SyntheticProbe{transport: c.http.Transport, chat: strings.TrimPrefix(c.models[0], "ollama/"), rank: c.embedding}
	probe.data.Evidence = []string{}
	c.http.Transport = probe
	return probe, nil
}

func (p *SyntheticProbe) Result() TrialData {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.data
}

var errProbe = errors.New("unexpected synthetic request")

func (p *SyntheticProbe) RoundTrip(r *http.Request) (*http.Response, error) {
	deny := func() (*http.Response, error) {
		if r.Body != nil {
			_ = r.Body.Close()
		}
		p.mu.Lock()
		p.data.Invalid = true
		p.mu.Unlock()
		return nil, errProbe
	}
	if r.Method != "POST" || r.Header.Get("Authorization") != "" || r.Header.Get("x-goog-api-key") != "" || r.Header.Get("Cookie") != "" || r.Header.Get("Proxy-Authorization") != "" {
		return deny()
	}
	endpoint := r.URL.String()
	if endpoint == local+"show" {
		return p.transport.RoundTrip(r)
	}
	rank := endpoint == local+"embed"
	if (endpoint != local+"chat" && !rank) || r.GetBody == nil {
		return deny()
	}
	duplicate, err := r.GetBody()
	if err != nil {
		return deny()
	}
	var req struct {
		Model    string
		Messages []struct {
			Role, Content string
			Images        [][]byte
		}
		Input    []string
		Truncate *bool
		Stream   bool
	}
	err = json.NewDecoder(io.LimitReader(duplicate, 2<<20)).Decode(&req)
	duplicate.Close()
	if err != nil {
		return deny()
	}
	var call TrialCall
	if rank {
		call.Count = len(req.Input)
		if p.rank == "" || req.Model != p.rank || call.Count == 0 || call.Count == 1 && !p.singleQuery || call.Count > 17 || req.Truncate == nil || *req.Truncate || len(req.Messages) != 0 {
			return deny()
		}
	} else {
		if req.Model != p.chat || !req.Stream || len(req.Input) != 0 || len(req.Messages) < 1 || len(req.Messages) > 2 {
			return deny()
		}
		if len(req.Messages) == 2 && (req.Messages[0].Role != "system" || len(req.Messages[0].Images) != 0) {
			return deny()
		}
		msg := req.Messages[len(req.Messages)-1]
		if msg.Role != "user" || len(msg.Images) > 1 {
			return deny()
		}
		call.Count = 1
		p.mu.Lock()
		if len(msg.Images) == 1 {
			p.data.JPEGBytes = len(msg.Images[0])
		} else if header, _, ok := strings.Cut(msg.Content, "\n用户当前的问题：\n"); ok && !strings.HasPrefix(msg.Content, "本次没有找到相关记忆。") {
			line := header[strings.LastIndexByte(header, '\n')+1:]
			if json.Unmarshal([]byte(line), &p.data.Evidence) != nil || len(p.data.Evidence) > 4 {
				p.data.Invalid = true
			}
		}
		p.mu.Unlock()
	}
	start := time.Now()
	finish := func(raw []byte) {
		p.mu.Lock()
		defer p.mu.Unlock()
		call.ElapsedMS = float64(time.Since(start).Microseconds()) / 1000
		slot := &p.data.Chat
		if rank {
			slot = &p.data.Rank
		}
		if *slot != nil {
			p.data.Invalid = true
			return
		}
		*slot = &call
		if len(raw) == 0 {
			return
		}
		if !rank {
			// Only the terminal NDJSON frame is a usage receipt. Reasoning
			// and intermediate content never enter the observation.
			raw = bytes.TrimSpace(raw)
			raw = raw[bytes.LastIndexByte(raw, '\n')+1:]
		}
		var end struct {
			Model  string
			Input  *int `json:"prompt_eval_count"`
			Output *int `json:"eval_count"`
			Cached *int `json:"prompt_eval_cached_count"`
			Done   bool
			Reason string `json:"done_reason"`
			Error  string
		}
		if json.Unmarshal(raw, &end) != nil || end.Model != req.Model || end.Error != "" || !rank && !end.Done {
			return
		}
		call.Input, call.Output, call.Cached, call.Done = end.Input, end.Output, end.Cached, end.Reason
	}
	res, err := p.transport.RoundTrip(r)
	if err != nil || res == nil || res.StatusCode != 200 {
		finish(nil)
		return res, err
	}
	res.Body = &trialBody{ReadCloser: res.Body, finish: finish}
	return res, nil
}

type trialBody struct {
	io.ReadCloser
	buf      bytes.Buffer
	finish   func([]byte)
	overflow bool
}

func (b *trialBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	if b.buf.Len()+n > 8<<20 {
		b.overflow = true
	}
	if !b.overflow {
		b.buf.Write(p[:n])
	}
	return n, err
}
func (b *trialBody) Close() error {
	err := b.ReadCloser.Close()
	if b.overflow {
		b.finish(nil)
	} else {
		b.finish(b.buf.Bytes())
	}
	return err
}
