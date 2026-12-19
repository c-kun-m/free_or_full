//go:build evalmodel

package harness

import "context"

// Evaluation helpers reuse the actual production prompts and selection rules.
// No extra paths are registered with the application.
func (rt *Runtime) EvaluationHybrid(ctx context.Context, owner, prompt string) ([]string, string, error) {
	return rt.recallHybrid(ctx, owner, prompt, nil)
}

func EvaluationTopic(prompt string) (string, string) {
	topic := retrievalTopic(prompt)
	return topic, queryInstruction + topic
}

func EvaluationPrompt(prompt string, facts []string, hybrid bool) string {
	return memoryPrompt(prompt, facts, hybrid)
}
