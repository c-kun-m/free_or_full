package harness

import (
	"regexp"
	"strings"
	"unicode/utf8"
)

// A request for an answer style can contain very common nouns like 记录
// or 答案. Use the question as the retrieval key only if the *entire*
// trailing clause is recognizable as formatting or uncertainty guidance.
// Leave names, constraints, multiple questions and the generation prompt alone.
var outputStyle = regexp.MustCompile(`^(?:请|就|只|要|用|给|出|直接|简单|简短|简洁|简要|一句话|一句|中文|回答|回复|作答|答|结论|说|明说|说明|告诉我|如果|若|如|没有|没|无|未|找到|找不到|查到|查不到|记录|资料|材料|信息|答案|证据|中|里|时|不知道|不清楚|不确定|未知|不要猜测|不要猜|别猜|即可|就好|[\s\p{Zs}。，“”「」：；！.!,:;"])+$`)

func retrievalTopic(prompt string) string {
	if utf8.RuneCountInString(prompt) > 512 || strings.Count(prompt, "？")+strings.Count(prompt, "?") != 1 {
		return prompt
	}
	end := strings.IndexAny(prompt, "？?")
	_, n := utf8.DecodeRuneInString(prompt[end:])
	suffix := strings.TrimSpace(prompt[end+n:])
	if suffix == "" || strings.TrimSpace(prompt[:end]) == "" || !outputStyle.MatchString(suffix) {
		return prompt
	}
	suffix = strings.ReplaceAll(suffix, "答案", "")
	for _, verb := range []string{"答", "说", "回复", "告诉我", "别猜", "不要猜"} {
		if strings.Contains(suffix, verb) {
			return prompt[:end+n]
		}
	}
	return prompt
}
