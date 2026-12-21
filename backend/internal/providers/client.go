// Package providers accepts operator-defined models only. Phones cannot supply
// upstream URLs, credentials, extra instructions or provider-specific options.
package providers

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"slices"
	"strings"
	"time"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/modelid"
)

const (
	deepSeek  = "https://api.deepseek.com/chat/completions"
	openAI    = "https://api.openai.com/v1/responses"
	gemini    = "https://generativelanguage.googleapis.com/v1beta/models/"
	local     = "http://127.0.0.1:11434/api/"
	maxTokens = 2048
)

type Client struct {
	http                              *http.Client
	models, background                []string
	vision                            []string
	embedding                         string
	openAIKey, geminiKey, deepSeekKey string
}

var modelName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._-]{0,99}$`)
var localName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,99}$`)

// New does not initiate requests. Only read explicitly selected API keys.
func New(open, google, ollama, deep string, getEnv func(string) string) (*Client, error) {
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.Proxy = nil // in particular, loopback requests must remain on this host
	c := &Client{http: &http.Client{Transport: tr, Timeout: 120 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, background: []string{}}
	for _, item := range []struct{ prefix, names string }{
		{"openai", open}, {"gemini", google}, {"deepseek", deep}, {"ollama", ollama},
	} {
		if item.names == "" {
			continue
		}
		for _, name := range strings.Split(item.names, ",") {
			name = strings.TrimSpace(name)
			id := item.prefix + "/" + name
			valid := modelName.MatchString(name)
			if item.prefix == "ollama" {
				valid = localName.MatchString(name) && !strings.Contains(strings.ToLower(name), "cloud") && !strings.Contains(name, "..")
				c.background = append(c.background, id)
			}
			if !valid || strings.HasPrefix(strings.ToLower(name), "sk-") || len(c.models) >= 32 || slices.Contains(c.models, id) {
				return nil, errors.New("invalid or duplicate model, or more than 32 models")
			}
			c.models = append(c.models, id)
		}
	}
	if len(c.models) == 0 {
		return nil, errors.New("choose --demo or at least one explicit model")
	}
	if open != "" {
		c.openAIKey = strings.TrimSpace(getEnv("OPENAI_API_KEY"))
		if c.openAIKey == "" {
			return nil, errors.New("missing OPENAI_API_KEY")
		}
	}
	if google != "" {
		c.geminiKey = strings.TrimSpace(getEnv("GEMINI_API_KEY"))
		if c.geminiKey == "" {
			return nil, errors.New("missing GEMINI_API_KEY")
		}
	}
	if deep != "" {
		c.deepSeekKey = strings.TrimSpace(getEnv("DEEPSEEK_API_KEY"))
		if c.deepSeekKey == "" {
			c.deepSeekKey = strings.TrimSpace(getEnv("ds-apikey"))
		}
		if c.deepSeekKey == "" {
			return nil, errors.New("missing DEEPSEEK_API_KEY or ds-apikey; use scripts/start-deepseek or select --demo for offline use")
		}
	}
	if len(c.background) == 0 {
		c.background = []string{"builtin/extractive"}
	}
	return c, nil
}

func (c *Client) Models() []string       { return slices.Clone(c.models) }
func (c *Client) Background() []string   { return slices.Clone(c.background) }
func (c *Client) VisionModels() []string { return slices.Clone(c.vision) }

// ConfigureVision is called before the client is published to the runtime.
// A chat model never inherits permission to receive photos implicitly.
func (c *Client) ConfigureVision(names string) error {
	var enabled []string
	if names != "" {
		for _, name := range strings.Split(names, ",") {
			id := "ollama/" + strings.TrimSpace(name)
			if !slices.Contains(c.models, id) || slices.Contains(enabled, id) {
				return errors.New("--ollama-vision must be a distinct subset of --ollama-local")
			}
			enabled = append(enabled, id)
		}
	}
	c.vision = enabled
	return nil
}

// Cloud photo uploads require a separate host switch in addition to the
// one-shot phone confirmation checked by SubmitImage.
func (c *Client) EnableDeepSeekVision() error {
	if !slices.Contains(c.models, modelid.Flash) || c.deepSeekKey == "" {
		return errors.New("--deepseek-vision requires DeepSeek Flash chat")
	}
	if !slices.Contains(c.vision, modelid.Flash) {
		c.vision = append(c.vision, modelid.Flash)
	}
	return nil
}

var upstream = &harness.Fault{Code: 502, Message: "模型连接或响应异常，请核对电脑上的模型配置"}
var incomplete = &harness.Fault{Code: 502, Message: "模型未完整返回回答，已停止且未自动重试"}
var outputLimit = &harness.Fault{Code: 502, Message: "已达到模型输出或上下文上限（含推理），请缩短问题或分步提问。未自动重试。"}

func (c *Client) post(ctx context.Context, endpoint string, body any) (io.ReadCloser, error) {
	return c.postChecked(ctx, endpoint, body, nil)
}

func (c *Client) postChecked(ctx context.Context, endpoint string, body any, allowed func() bool) (io.ReadCloser, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	data, err := json.Marshal(body)
	if err != nil {
		return nil, upstream
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(data))
	if err != nil {
		return nil, upstream
	}
	req.Header.Set("Content-Type", "application/json")
	switch {
	case endpoint == deepSeek:
		req.Header.Set("Authorization", "Bearer "+c.deepSeekKey)
	case endpoint == openAI:
		req.Header.Set("Authorization", "Bearer "+c.openAIKey)
	case strings.HasPrefix(endpoint, gemini):
		req.Header.Set("x-goog-api-key", c.geminiKey)
	case endpoint == local+"show", endpoint == local+"chat", endpoint == local+"embed":
	default:
		return nil, upstream
	}
	if allowed != nil && !allowed() {
		return nil, &harness.Fault{Code: 409, Message: "所选记忆已变化或暂时不可用，已停止发送。请重新提问。"}
	}
	res, err := c.http.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, upstream
	}
	// Let metered callers verify a fully buffered receipt even on concurrent
	// cancellation. The request context still aborts outstanding I/O.
	if res.StatusCode == 200 {
		return res.Body, nil
	}
	res.Body.Close()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	switch res.StatusCode {
	case 401, 403:
		return nil, &harness.Fault{Code: 502, Message: "模型授权失败，请在电脑上检查凭证和模型权限"}
	case 402:
		return nil, &harness.Fault{Code: 502, Message: "模型服务余额不足，未自动重试"}
	case 429:
		return nil, &harness.Fault{Code: 502, Message: "模型服务限流或额度不足，未自动重试"}
	}
	return nil, upstream
}

// Reject remote aliases prior to sending any prompt. The operator must also
// run a trusted local Ollama daemon in offline mode.
func (c *Client) checkLocal(ctx context.Context, name, capability string) error {
	r, err := c.post(ctx, local+"show", map[string]string{"model": name})
	if err != nil {
		return err
	}
	defer r.Close()
	var info struct {
		Host         string         `json:"remote_host"`
		Remote       string         `json:"remote_model"`
		Metadata     map[string]any `json:"model_info"`
		Capabilities []string       `json:"capabilities"`
	}
	data, readErr := io.ReadAll(io.LimitReader(r, (4<<20)+1))
	if readErr != nil || len(data) > 4<<20 || json.Unmarshal(data, &info) != nil || info.Host != "" || info.Remote != "" || len(info.Metadata) == 0 {
		return &harness.Fault{Code: 502, Message: "未能确认该模型在电脑本地运行，请检查 Ollama 设置"}
	}
	if capability != "" && !slices.Contains(info.Capabilities, capability) {
		return &harness.Fault{Code: 502, Message: "此本地模型未声明所需能力，请检查模型和 Ollama 版本"}
	}
	return nil
}

func (c *Client) Generate(ctx context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	return c.generate(ctx, in, emit, maxTokens)
}

func (c *Client) generate(ctx context.Context, in harness.Input, emit func(string) error, localLimit int) (harness.Response, error) {
	var empty harness.Response
	if !slices.Contains(c.models, in.Model) || in.ToolResult != "" {
		return empty, harness.ErrInvalid
	}
	kind, name, _ := strings.Cut(in.Model, "/")
	capability := ""
	if in.ImageJPEG != nil {
		if (kind != "ollama" && in.Model != modelid.Flash) || !slices.Contains(c.vision, in.Model) || len(in.History) != 0 ||
			in.MemoryAllowed != nil ||
			len(in.ImageJPEG) == 0 || len(in.ImageJPEG) > harness.MaxImageBytes {
			return empty, harness.ErrInvalid
		}
		capability = "vision"
	}
	messages := append(slices.Clone(in.History), harness.Message{Role: "user", Content: in.Prompt})
	var endpoint string
	var body map[string]any
	switch kind {
	case "deepseek":
		endpoint = deepSeek
		// Flash is the interactive route. Reasoning only runs when the user
		// explicitly switches to Pro. Hidden reasoning is never a chat delta.
		mode := "disabled"
		if in.Model == modelid.Pro {
			mode = "enabled"
		}
		body = map[string]any{"model": name, "messages": messages, "stream": true, "max_tokens": maxTokens,
			"stream_options": map[string]bool{"include_usage": true}, "thinking": map[string]string{"type": mode}}
		if in.Model == modelid.Pro {
			// Reasoning and the visible response share the same token cap.
			body["reasoning_effort"] = "low"
		}
		if in.ImageJPEG != nil {
			body["messages"] = []map[string]any{{
				"role": "user", "content": []map[string]any{
					{"type": "text", "text": in.Prompt},
					{"type": "image_url", "image_url": map[string]string{
						"url": "data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(in.ImageJPEG),
					}},
				},
			}}
		}
	case "openai":
		endpoint = openAI
		body = map[string]any{"model": name, "store": false, "stream": true, "input": messages, "max_output_tokens": maxTokens}
	case "gemini":
		endpoint = gemini + name + ":streamGenerateContent?alt=sse"
		contents := make([]map[string]any, 0, len(messages))
		for _, m := range messages {
			role := m.Role
			if role == "assistant" {
				role = "model"
			}
			contents = append(contents, map[string]any{"role": role, "parts": []map[string]string{{"text": m.Content}}})
		}
		body = map[string]any{"contents": contents, "generationConfig": map[string]int{"maxOutputTokens": maxTokens}}
	case "ollama":
		if err := c.checkLocal(ctx, name, capability); err != nil {
			return empty, err
		}
		endpoint = local + "chat"
		body = map[string]any{"model": name, "messages": messages, "stream": true, "options": map[string]int{"num_predict": localLimit}}
		if in.ImageJPEG != nil {
			body["messages"] = []map[string]any{{"role": "user", "content": in.Prompt, "images": [][]byte{in.ImageJPEG}}}
		}
	default:
		return empty, harness.ErrInvalid
	}
	res, err := c.postChecked(ctx, endpoint, body, in.MemoryAllowed)
	if err != nil {
		return empty, err
	}
	defer res.Close()
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	var terminal func([]byte)
	if kind == "deepseek" && in.ReportUsage != nil {
		// DeepSeek attaches usage to the final choice. An absent or malformed
		// receipt is unknown, never zero. The background ledger is separate.
		terminal = func(line []byte) {
			var r receipt
			if json.Unmarshal(line, &r) != nil {
				return
			}
			if u, ok := r.countsFor(name, maxTokens); ok {
				in.ReportUsage(u)
			}
		}
	}
	err = readStreamObserved(res, kind, emit, terminal)
	if ctx.Err() != nil {
		return empty, ctx.Err()
	}
	return empty, err
}
