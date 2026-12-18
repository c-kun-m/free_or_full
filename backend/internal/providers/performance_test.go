package providers

import (
	"io"
	"net/http"
	"strings"
	"testing"

	"phoneassistant/internal/harness"
)

// In-memory provider responses keep CPU and allocation measurements separate
// from TLS, network delay and the model's generation time.
type receiptTransport string

func (r receiptTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	req.Body.Close()
	return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(string(r)))}, nil
}

func BenchmarkMeteredRequest(b *testing.B) {
	c, err := New("", "", "", "deepseek-flash", func(string) string { return "dummy-DEEPSEEK_API_KEY" })
	if err != nil {
		b.Fatal(err)
	}
	reply := strings.Replace(completeReceipt, "摘要", strings.Repeat("测", 800), 1)
	c.http.Transport = receiptTransport(reply)
	in := harness.Input{Model: modelID, Prompt: strings.Repeat("测", 4000)}
	b.ReportAllocs()
	for b.Loop() {
		usage, err := c.GenerateMetered(b.Context(), in, func(string) error { return nil })
		if err != nil || usage.OutputTokens != 11 {
			b.Fatal(err)
		}
	}
}

func BenchmarkDeepSeekStream(b *testing.B) {
	part := `data: {"choices":[{"delta":{"content":"一段文本"},"finish_reason":null}]}

`
	stream := strings.Repeat(part, 256) + `data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

data: [DONE]

`
	b.ReportAllocs()
	b.SetBytes(int64(len(stream)))
	for b.Loop() {
		if err := readStream(strings.NewReader(stream), "deepseek", func(string) error { return nil }); err != nil {
			b.Fatal(err)
		}
	}
}
