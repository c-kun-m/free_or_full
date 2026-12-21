package harness

import (
	"context"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"phoneassistant/internal/memory"
)

// Focused recall is a per-turn option. It uses only the existing owner's
// lexical index and never calls a model, an external search, or an embedder.
func (rt *Runtime) recallFocused(ctx context.Context, owner, query string, history []Message, local bool) ([]string, error) {
	previous := ""
	for i := len(history) - 1; i >= 0; i-- {
		if history[i].Role == "user" {
			previous = history[i].Content
			break
		}
	}
	lookup := memory.RecallContext
	if local {
		lookup = memory.RecallLocalContext
	}
	return focusEvidence(query, previous, func(q string) ([]string, error) {
		return lookup(ctx, rt.db.DB, owner, q)
	})
}

var privateHistory = regexp.MustCompile(`(?i)密码|校验码|验证码|口令|密钥|令牌|password|credential|secret|access[_ -]?token`)
var identifierQuestion = regexp.MustCompile(`^(?:请|帮我|查一下|查询|告诉我|我的|我|这次的|(?:上|下|本|这)(?:个?月|周|星期)的?|(?:去年|今年|明年|今天|明天|昨天)的?)*([\p{Han}a-z]{2,18}?)(?:编号|号码|序列号|号|代码|编码)(?:是多少|是什么|多少|是啥|呢)?$`)
var explicitIdentifier = regexp.MustCompile(`^(?:的)?(?:编号|号码|序列号|号|编码|代码|还没有|未分配|暂未|没有分配|未确定|未提供)`)
var inferredIdentifier = regexp.MustCompile(`^(?:是|为|改为|换成|现在是|分到|分配到|:|：|=)?(?:[a-z]{1,6}[-_]?)?[0-9０-９〇零一二三四五六七八九十两]+[a-z0-9_-]*`)

// A price, appointment time, room capacity or street number elsewhere
// in the same note is not evidence of the requested identifier.
func supportsIdentifier(subject, row string) bool {
	text := strings.Join(strings.Fields(strings.ToLower(row)), "")
	for {
		_, suffix, found := strings.Cut(text, subject)
		if !found {
			return false
		}
		if explicitIdentifier.MatchString(suffix) {
			return true
		}
		if id := inferredIdentifier.FindString(suffix); id != "" {
			rest := strings.TrimPrefix(suffix, id)
			first, _ := utf8.DecodeRuneInString(rest)
			if !strings.ContainsRune("元角分块人位点时天个月岁折米%％：:", first) && !strings.HasPrefix(rest, "号楼") {
				return true
			}
		}
		text = suffix
	}
}

// Only require a value-like cue in a short, single-item identifier request.
// A record about an office, opening hours or directions need not say the
// identifier. A note explicitly stating that the value is absent can be useful.
func identifierSubject(query string) string {
	q := strings.TrimFunc(strings.ToLower(query), func(r rune) bool { return unicode.IsPunct(r) || unicode.IsSpace(r) })
	if strings.ContainsAny(q, "和与、，,") || strings.Contains(q, "几号") || strings.Contains(q, "分别") {
		return ""
	}
	if parts := identifierQuestion.FindStringSubmatch(q); len(parts) > 0 {
		return parts[1]
	}
	return ""
}

func focusEvidence(query, previous string, lookup lookupFacts) ([]string, error) {
	if utf8.RuneCountInString(query) > 512 || memory.Sensitive(query) {
		return nil, nil
	}
	topic := retrievalTopic(query)
	// Never use an assistant response as a search query. Only a short
	// demonstrative follow-up may bring in the preceding user's subject.
	if utf8.RuneCountInString(previous) > 48 || memory.Sensitive(previous) || privateHistory.MatchString(previous) ||
		!strings.Contains(topic, "那家") && !strings.Contains(topic, "那个") {
		previous = ""
	}
	subject := identifierSubject(topic)
	words := concepts(topic + " " + expandQuery(topic, previous))
	bounded := func(key string) ([]string, error) {
		rows, err := lookup(key)
		if err != nil {
			return nil, err
		}
		out := make([]string, 0, min(4, len(rows)))
		for _, row := range rows[:min(4, len(rows))] {
			if otherPeriod(topic, row) || memory.Sensitive(row) {
				continue
			}
			if subject != "" && !supportsIdentifier(subject, row) {
				continue
			}
			if len(words) > 0 && len(matchesIn(row, words)) == 0 &&
				slices.ContainsFunc(uninformative, func(term string) bool { return strings.Contains(topic, term) && strings.Contains(row, term) }) {
				// A shared pronoun or question phrase on its own is insufficient.
				// A tag-only match with no body overlap remains eligible.
				continue
			}
			if !slices.Contains(out, row) {
				out = append(out, row)
			}
		}
		return out, nil
	}
	raw, err := bounded(topic)
	if err != nil {
		return nil, err
	}
	_, selected, err := tiedEvidence(topic, previous, raw, bounded)
	return selected, err
}
