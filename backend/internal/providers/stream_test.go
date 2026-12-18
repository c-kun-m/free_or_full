package providers

import (
	"strings"
	"testing"
)

func TestDeepSeekStreamRequiresBothTerminalEvents(t *testing.T) {
	const text = `data: {"choices":[{"delta":{"content":"正文"},"finish_reason":null}]}

`
	const stop = `data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

`
	const done = "data: [DONE]\n\n"
	for _, tc := range []struct {
		name, tail string
		success    bool
	}{
		{"complete", stop + ": keep-alive\n\n" + done, true},
		{"lost terminator", stop, false},
		{"missing stop", done, false},
		{"additional delta", stop + text + done, false},
		{"error instead of terminator", stop + "data: {\"error\":{\"message\":\"private\"}}\n\n", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var output strings.Builder
			err := readStream(strings.NewReader(text+tc.tail), "deepseek", func(part string) error {
				output.WriteString(part)
				return nil
			})
			if (err == nil) != tc.success || output.String() != "正文" {
				t.Fatalf("stream status %v with %q", err, output.String())
			}
		})
	}
}
