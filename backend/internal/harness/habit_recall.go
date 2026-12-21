package harness

import (
	"regexp"
	"slices"
	"strings"
	"unicode/utf8"

	"phoneassistant/internal/memory"
)

// A small vocabulary for first-person habit questions. It describes situations
// and actions independently, never objects, answers or document IDs. Ordinary
// recall, hybrid recall and conversational open-ended prompts do not use it.
type habitTerms []string

var situations = []habitTerms{
	strings.Fields("下雨天 下雨 雨天 落雨"),
	strings.Fields("上班路上 上班途中 通勤 上下班路上"),
	strings.Fields("公务出行 商务出行 出差 公干"),
	strings.Fields("运动之后 锻炼之后 运动完 锻炼完 健身完 运动后 锻炼后 健身后"),
	strings.Fields("睡觉之前 睡觉前 入睡前 临睡前 睡前 上床前"),
	strings.Fields("打瞌睡 犯困 发困 困倦 困的时候 困了 困时 提神 醒脑"),
	strings.Fields("早餐 早饭"),
	strings.Fields("午餐 午饭"),
	strings.Fields("晚餐 晚饭"),
	strings.Fields("工作日 上班日"),
	strings.Fields("周末 双休日"),
}

var actions = []habitTerms{
	strings.Fields("饮用 喝 饮"),
	strings.Fields("食用 吃"),
	strings.Fields("携带 带上 带着 带"),
	strings.Fields("乘坐 搭乘 搭 坐 乘"),
	strings.Fields("穿着 穿上 穿"),
	strings.Fields("收听 听"),
}

func habitGroup(sets []habitTerms, word string) habitTerms {
	for _, group := range sets {
		if slices.Contains(group, word) {
			return group
		}
	}
	return nil
}

func alternatives(groups []habitTerms) string {
	var all []string
	for _, words := range groups {
		for _, word := range words {
			all = append(all, regexp.QuoteMeta(word))
		}
	}
	return "(" + strings.Join(all, "|") + ")"
}

// Anchoring rejects other subjects, negation, quotes and unrelated clauses.
// Accept habitual predicates and terse notes of the form routine + verb + object.
const habitModifiers = `(?:的时候|时候|时|我|就|喜欢|通常|习惯|一般|随身|平时|平常|总是|经常|都|爱|只|常|会){0,6}`

var habitQuestion = regexp.MustCompile(`^(?:请问|帮我想想|告诉我)?我(?:平时|平常|通常|一般|经常|在|想|为了|每次){0,3}` +
	alternatives(situations) + habitModifiers + alternatives(actions) + `(?:什么|啥)(?:呢|呀|啊)?$`)

var comparedHabits = regexp.MustCompile(`^(?:我)?` + alternatives(situations) +
	`(?:和|与|、)` + alternatives(situations) + `(?:分别|各自|各)` + alternatives(actions) + `(?:什么|啥)(?:呢|呀|啊)?$`)

var habitFact = regexp.MustCompile(`^((?:每次|当|如果|我|一旦|每逢|在|想|为了|一般|通常|平时|平常|经常|现在|目前|觉得|感觉){0,4})` +
	alternatives(situations) + "(?:早晨|早上|上午|中午|下午|晚上)?[，,]?(" + habitModifiers + ")" +
	`((?:现在|目前|已经|再也)?(?:不再|不愿|不喜欢|不想|从不|不))?` + alternatives(actions) + `([^。；;，,：:！？!?\r\n]{1,48})$`)

type habit struct {
	condition, action habitTerms
}

func habitFor(question string) (habit, bool) {
	phrase := strings.TrimRight(strings.TrimSpace(question), "？?。")
	match := habitQuestion.FindStringSubmatch(phrase)
	if match == nil {
		return habit{}, false
	}
	return habit{habitGroup(situations, match[1]), habitGroup(actions, match[2])}, true
}

// Keep both sides of a comparison, even if the first side has
// several equally ranked answers. Never make more than two lookups.
func compareHabitEvidence(question string, lookup lookupFacts) ([]string, bool, error) {
	match := comparedHabits.FindStringSubmatch(strings.TrimRight(strings.TrimSpace(question), "？?。"))
	if match == nil {
		return nil, false, nil
	}
	var out []string
	for _, label := range match[1:3] {
		side := habit{habitGroup(situations, label), habitGroup(actions, match[3])}
		rows, err := side.recall(lookup)
		if err != nil {
			return nil, true, err
		}
		for _, row := range rows[:min(2, len(rows))] {
			if !slices.Contains(out, row) {
				out = append(out, row)
			}
		}
	}
	return out, true, nil
}

func (h habit) parse(text string) (object string, denied bool) {
	if utf8.RuneCountInString(text) > 96 || memory.Sensitive(text) || privateHistory.MatchString(text) {
		return "", false
	}
	text = strings.TrimSuffix(strings.TrimSpace(text), "。")
	m := habitFact.FindStringSubmatch(text)
	if m == nil {
		// The first clause of a correction can invalidate an old habit,
		// but never send an unverified second clause as a new preference.
		if end := strings.IndexAny(text, "，,。;；"); end > 0 {
			m = habitFact.FindStringSubmatch(text[:end])
			if m == nil || m[4] == "" {
				return "", false
			}
		}
	}
	if m == nil || !slices.Contains(h.condition, m[2]) || !slices.Contains(h.action, m[5]) {
		return "", false
	}
	if cues := m[1] + m[3]; cues != "" && !strings.ContainsAny(cues, "我会常惯爱喜") &&
		!strings.Contains(cues, "一般") && !strings.Contains(cues, "平时") {
		return "", false
	}
	// A verb substring inside a different word (e.g. 饮食 or 坐标),
	// an unanswered question or old/negative preference is not a value.
	for _, fragment := range []string{"什么", "啥", "不知道", "以前", "不再", "还没", "未定", "不确定", "建议", "别人", "可以", "有助", "推荐", "应该", "的话", "吗"} {
		if strings.Contains(m[6], fragment) {
			return "", false
		}
	}
	for _, word := range []string{"饮食", "饮料机", "饮水机", "喝彩", "吃亏", "听说", "坐标", "坐着", "乘法", "带来", "带领", "穿过", "穿越"} {
		if strings.HasPrefix(m[5]+m[6], word) {
			return "", false
		}
	}
	return strings.TrimSuffix(m[6], "了"), m[4] != ""
}

func (h habit) recall(lookup lookupFacts) ([]string, error) {
	// One permission-filtered lookup. Keep at most four results after screening.
	// Use complete situation aliases to find the rows; the second independent
	// condition is verified on the returned text, never inferred from a tag.
	// Give indexed bigrams around the action a chance to outrank
	// unrelated facts about a frequent routine. The existing index
	// limits this probe to 64 terms even for the largest vocabulary.
	keys := make([]string, 0, 32)
	keys = append(keys, h.condition...)
	for _, verb := range h.action {
		if utf8.RuneCountInString(verb) > 1 {
			keys = append(keys, verb)
			continue
		}
		for _, lead := range []string{"会", "常", "爱", "喜欢", "习惯", "我", "时"} {
			keys = append(keys, lead+verb)
		}
		for _, condition := range h.condition {
			keys = append(keys, condition+verb)
		}
	}
	rows, err := lookup(strings.Join(keys, " "))
	if err != nil {
		return nil, err
	}
	// Rank is not chronology. If an eligible note contradicts the same
	// object, withhold that preference regardless of the two rows' order.
	// A denial about a different action, person or situation has no effect.
	type candidate struct{ row, object string }
	var positive []candidate
	var denied, out []string
	for _, row := range rows[:min(len(rows), 16)] {
		object, negative := h.parse(row)
		if object == "" {
			continue
		}
		if negative {
			denied = append(denied, object)
		} else {
			positive = append(positive, candidate{row, object})
		}
	}
	for _, item := range positive {
		if !slices.Contains(out, item.row) && !slices.ContainsFunc(denied, func(value string) bool {
			return strings.HasSuffix(item.object, value) || strings.HasSuffix(value, item.object)
		}) {
			out = append(out, item.row)
		}
	}
	return out[:min(len(out), 4)], nil
}
