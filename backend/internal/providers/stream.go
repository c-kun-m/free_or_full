package providers

import (
	"bufio"
	"encoding/json"
	"io"
	"strings"
)

// Only user-visible text is forwarded. Reasoning, thought parts, tool calls
// and untrusted provider error payloads never enter chat or application logs.
func parse(kind, data string) (string, bool, error) {
	switch kind {
	case "deepseek":
		var event struct {
			Error   json.RawMessage
			Choices []struct {
				Delta  struct{ Content string }
				Finish string `json:"finish_reason"`
			}
		}
		if data == "[DONE]" {
			return "", false, incomplete
		}
		if json.Unmarshal([]byte(data), &event) != nil || event.Error != nil {
			return "", false, upstream
		}
		if len(event.Choices) == 0 {
			return "", false, nil
		}
		item := event.Choices[0]
		if item.Finish != "" && item.Finish != "stop" {
			return "", false, incomplete
		}
		return item.Delta.Content, item.Finish == "stop", nil
	case "openai":
		var event struct {
			Type  string
			Delta json.RawMessage
		}
		if json.Unmarshal([]byte(data), &event) != nil || event.Type == "" {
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
		if json.Unmarshal([]byte(data), &event) != nil || event.Error != nil {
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
		if json.Unmarshal([]byte(data), &event) != nil || event.Error != "" {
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
	scanner := bufio.NewScanner(io.LimitReader(r, 8<<20))
	scanner.Buffer(make([]byte, 4096), 1<<20)
	var payload strings.Builder
	total := 0
	for scanner.Scan() {
		line := scanner.Text()
		if kind != "ollama" {
			if line != "" {
				if part, ok := strings.CutPrefix(line, "data:"); ok {
					if payload.Len() > 0 {
						payload.WriteByte('\n')
					}
					payload.WriteString(strings.TrimPrefix(part, " "))
					if payload.Len() > 1<<20 {
						return upstream
					}
				}
				continue
			}
			line = payload.String()
			payload.Reset()
		}
		if line == "" {
			continue
		}
		text, done, err := parse(kind, line)
		if err != nil {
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
		if done && total > 0 {
			return nil
		}
		if done {
			return incomplete
		}
	}
	return incomplete
}
