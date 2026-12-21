// Package harness owns the execution loop. Providers issue one request at
// a time. Even a follow-up after a tool result must acquire its own permit.
package harness

import (
	"context"
	"errors"
	"strings"
	"time"
)

type Message struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}
type Input struct {
	Model, Prompt, ToolResult string
	History                   []Message
	// Only for explicitly authorized, one-shot vision requests.
	ImageJPEG []byte `json:"-"`
	// Recheck selected facts after provider readiness checks, just before
	// writing a request. Never transmit this function or store its inputs.
	MemoryAllowed func() bool `json:"-"`
	// Foreground provider receipt only. It is not a background spending permit.
	ReportUsage func(Usage) `json:"-"`
}

// Usage reports upstream billable token counts. Zero values mean missing evidence.
type Usage struct {
	InputTokens  int64
	OutputTokens int64
}
type MeteredProvider interface {
	GenerateMetered(context.Context, Input, func(string) error) (Usage, error)
}
type Response struct{ Tool string }
type Provider interface {
	Generate(context.Context, Input, func(string) error) (Response, error)
}
type Attempt func(context.Context, func(context.Context) error) error

func Loop(ctx context.Context, model Provider, in Input, maxSteps int, attempt Attempt, emit func(string) error) error {
	for step := 0; step < maxSteps; step++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		var next Response
		err := attempt(ctx, func(call context.Context) error {
			var err error
			next, err = model.Generate(call, in, emit)
			return err
		})
		if err != nil {
			return err
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		switch next.Tool {
		case "":
			return nil
		case "clock":
			in.ToolResult = time.Now().UTC().Format(time.RFC3339)
		default:
			return errors.New("tool not permitted")
		}
	}
	return errors.New("step limit reached")
}

// DemoModel is explicitly selected by the operator. It has no network access.
type DemoModel struct{}

func (DemoModel) Generate(ctx context.Context, in Input, emit func(string) error) (Response, error) {
	if in.Prompt == "demo:clock" && in.ToolResult == "" {
		return Response{Tool: "clock"}, nil
	}
	if err := emit("模拟回复："); err != nil {
		return Response{}, err
	}
	if in.Prompt == "hold" {
		<-ctx.Done()
		return Response{}, ctx.Err()
	}
	text := in.Prompt
	if in.ToolResult != "" {
		text = in.ToolResult
	}
	for _, part := range strings.Fields(text) {
		select {
		case <-ctx.Done():
			return Response{}, ctx.Err()
		case <-time.After(40 * time.Millisecond):
		}
		if err := emit(part + " "); err != nil {
			return Response{}, err
		}
	}
	return Response{}, nil
}
