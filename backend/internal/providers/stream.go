package providers

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"strings"
)

// Only user-visible text is forwarded. Reasoning, thought parts, tool calls
// and untrusted provider error payloads never enter chat or application logs.
func parse(kind string, data []byte) (string, bool, error) {
	switch kind {
	case "deepseek":
		var event struct {
			Error   json.RawMessage
			Choices []struct {
				Delta  struct{ Content string }
				Finish string `json:"finish_reason"`
			}
		}
		if bytes.Equal(data, []byte("[DONE]")) {
			return "", false, incomplete
		}
		if json.Unmarshal(data, &event) != nil || event.Error != nil && string(event.Error) != "null" || len(event.Choices) > 1 {
			return "", false, upstream
		}
		if len(event.Choices) == 0 {
			return "", false, nil
		}
		item := event.Choices[0]
		if item.Finish == "length" {
			return "", true, outputLimit
		}
		if item.Finish != "" && item.Finish != "stop" {
			return "", false, incomplete
		}
		return item.Delta.Content, item.Finish == "stop", nil
	case "openai":
		var event struct {
			Type  string
			Delta json.RawMessage
		}
		if json.Unmarshal(data, &event) != nil || event.Type == "" {
			return "", false, upstream
		}
		switch event.Type {
		case "response.output_text.delta", "response.refusal.delta":
			var s string
			if json.Unmarshal(event.Delta, &s) != nil {
				return "", false, upstream
			}
			return s, false, nil
		case "response.completed":
			return "", true, nil
		case "response.incomplete", "response.failed", "error":
			return "", false, incomplete
		}
	case "gemini":
		var event struct {
			Error      json.RawMessage
			Candidates []struct {
				Content struct {
					Parts []struct {
						Text    string
						Thought bool
					}
				}
				FinishReason string
			}
		}
		if json.Unmarshal(data, &event) != nil || event.Error != nil {
			return "", false, upstream
		}
		if len(event.Candidates) == 0 {
			return "", false, nil
		}
		item := event.Candidates[0]
		if item.FinishReason != "" && item.FinishReason != "STOP" {
			return "", false, incomplete
		}
		var s strings.Builder
		for _, p := range item.Content.Parts {
			if !p.Thought {
				s.WriteString(p.Text)
			}
		}
		return s.String(), item.FinishReason == "STOP", nil
	case "ollama":
		var event struct {
			Error   string
			Message struct{ Content string }
			Done    bool
			Reason  string `json:"done_reason"`
		}
		if json.Unmarshal(data, &event) != nil || event.Error != "" {
			return "", false, upstream
		}
		if event.Done && event.Reason != "" && event.Reason != "stop" {
			return "", false, incomplete
		}
		return event.Message.Content, event.Done, nil
	}
	return "", false, nil
}

func readStream(r io.Reader, kind string, emit func(string) error) error {
	return readStreamObserved(r, kind, emit, nil)
}

func readStreamObserved(r io.Reader, kind string, emit func(string) error, last func([]byte)) error {
	scanner := bufio.NewScanner(io.LimitReader(r, 8<<20))
	scanner.Buffer(make([]byte, 4096), 1<<20)
	// Reuse one SSE frame buffer. Decoding completes before the next scan.
	var payload []byte
	total := 0
	waitDeepSeekDone := false
	var finalErr error
	var receiptFrame []byte
	for scanner.Scan() {
		line := scanner.Bytes()
		if kind != "ollama" {
			if len(line) != 0 {
				if part, ok := bytes.CutPrefix(line, []byte("data:")); ok {
					if len(payload) > 0 {
						payload = append(payload, '\n')
					}
					part = bytes.TrimPrefix(part, []byte(" "))
					if len(payload)+len(part) > 1<<20 {
						return upstream
					}
					payload = append(payload, part...)
				}
				continue
			}
			line = payload
			payload = payload[:0]
		}
		if len(line) == 0 {
			continue
		}
		// A DeepSeek stop reason ends the choice. Only the following [DONE]
		// completes its SSE response. EOF or extra data here is not success.
		if waitDeepSeekDone {
			if bytes.Equal(line, []byte("[DONE]")) {
				if last != nil {
					last(receiptFrame)
				}
				return finalErr
			}
			return incomplete
		}
		text, done, err := parse(kind, line)
		if err == outputLimit {
			finalErr = err
		} else if err != nil {
			return err
		}
		if text != "" {
			total += len(text)
			if total > 64<<10 {
				return incomplete
			}
			if err = emit(text); err != nil {
				return err
			}
		}
		if done {
			if total == 0 && finalErr == nil {
				return incomplete
			}
			if kind != "deepseek" {
				return nil
			}
			if last != nil {
				// The SSE frame buffer is reused until [DONE]. Only accept
				// complete streams, including a billed length-limited answer.
				receiptFrame = bytes.Clone(line)
			}
			waitDeepSeekDone = true
		}
	}
	return incomplete
}
