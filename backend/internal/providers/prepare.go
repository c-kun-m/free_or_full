package providers

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	"image/jpeg"
	"strings"
	"time"

	"phoneassistant/internal/harness"
)

// LocalPreparation records completed synthetic requests. It carries no model
// output, vector, prompt, credential or device data.
type LocalPreparation struct {
	SyntheticImage bool                `json:"synthetic_image"`
	ChatMS         float64             `json:"chat_ms"`
	Ranking        *RankingPreparation `json:"ranking,omitempty"`
}

type RankingPreparation struct {
	FirstMS       float64 `json:"first_ms"`
	ChatRecheckMS float64 `json:"chat_recheck_ms"`
	RecheckMS     float64 `json:"recheck_ms"`
	BudgetMS      int64   `json:"budget_ms"`
}

// PrepareLocal is a one-shot desktop action. It is never invoked by the
// service, the phone or a scheduled job. Even a configured cloud client is
// ineligible. Keep the same local-origin checks as ordinary requests.
func (c *Client) PrepareLocal(ctx context.Context) (LocalPreparation, error) {
	var result LocalPreparation
	if len(c.models) != 1 || !strings.HasPrefix(c.models[0], "ollama/") {
		return result, errors.New("--prepare-local requires exactly one local chat model")
	}
	ctx, cancel := context.WithTimeout(ctx, 180*time.Second)
	defer cancel()
	if c.embedding != "" {
		if err := c.checkLocal(ctx, c.embedding, "embedding"); err != nil {
			return result, fmt.Errorf("记忆模型未通过本机检查，已停止预热。%w", err)
		}
	}
	input := harness.Input{Model: c.models[0], Prompt: "本机合成测试。只回复数字 6。"}
	if len(c.vision) > 0 {
		// No filesystem input. Use a simple gray ramp with a white stripe.
		img := image.NewGray(image.Rect(0, 0, 256, 192))
		for i := range img.Pix {
			img.Pix[i] = byte(i % img.Stride)
			if y := i / img.Stride; y >= 90 && y <= 100 {
				img.Pix[i] = 255
			}
		}
		var buf bytes.Buffer
		if err := jpeg.Encode(&buf, img, nil); err != nil {
			return result, err
		}
		input.ImageJPEG = buf.Bytes()
		result.SyntheticImage = true
	}
	chat := func(in harness.Input) (float64, error) {
		start := time.Now()
		visible := false
		_, err := c.generate(ctx, in, func(s string) error {
			visible = visible || strings.TrimSpace(s) != ""
			return nil
		}, 32)
		if err == nil && !visible {
			err = incomplete
		}
		return float64(time.Since(start).Microseconds()) / 1000, err
	}
	var err error
	if result.ChatMS, err = chat(input); err != nil {
		return result, fmt.Errorf("本机对话预热未完成，请检查模型能力，优先使用能直接回答的模型。%w", err)
	}
	if c.embedding == "" {
		return result, nil
	}
	// Exercise two different, bounded batches separated by a chat. This
	// exposes eviction on hosts where both models cannot stay loaded.
	rank := func(limited context.Context, subject string) (float64, error) {
		batch := []string{subject + "在哪一排？"}
		for i := 1; i <= 6; i++ {
			batch = append(batch, fmt.Sprintf("本机合成测试，%s的第%d排标记是%d。", subject, i, i+1))
		}
		start := time.Now()
		_, err := c.EmbedLocal(limited, batch, func() bool { return limited.Err() == nil })
		return float64(time.Since(start).Microseconds()) / 1000, err
	}
	times := &RankingPreparation{BudgetMS: harness.EmbeddingBudget.Milliseconds()}
	result.Ranking = times
	if times.FirstMS, err = rank(ctx, "彩色纸片"); err != nil {
		return result, fmt.Errorf("本机记忆预热未完成。%w", err)
	}
	if times.ChatRecheckMS, err = chat(harness.Input{Model: input.Model, Prompt: "本机合成测试。只回复数字 9。"}); err != nil {
		return result, fmt.Errorf("本机对话复测未完成。%w", err)
	}
	limited, stop := context.WithTimeout(ctx, harness.EmbeddingBudget)
	defer stop()
	times.RecheckMS, err = rank(limited, "蓝色积木")
	if err == nil {
		err = limited.Err()
	}
	if err == nil && times.RecheckMS >= float64(times.BudgetMS) {
		err = context.DeadlineExceeded
	}
	if err != nil {
		return result, fmt.Errorf("本机记忆复测未在 %d 毫秒内通过，请检查模型能否同时驻留。%w", times.BudgetMS, err)
	}
	return result, nil
}
