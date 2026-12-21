package harness

import (
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Preserve the subject across short, mixed-language and follow-up
// questions. Sharing a single word of a proper name is insufficient.
type focusScope struct {
	name      string
	role      string
	transit   bool
	referents []string
}

var compoundName = regexp.MustCompile(`[a-z][a-z0-9_-]+(?: [a-z0-9_-]+)+`)
var transitObject = regexp.MustCompile(`(?:地铁|公交|交通|乘车|轨道交通)(?:时|用|刷|专用|那张|那一张|的){0,4}卡`)
var referenceFillers = strings.Fields("我们 刚才 之前 上次 前面 现在 正在 我想 准备 我们说的 说到 说过 提到 讨论 在说 那家 那个 关于 记得")

func restrictFocus(query, previous string) focusScope {
	var scope focusScope
	if !ambiguousClause.MatchString(query) {
		scope.role = explicitRole(query)
	}
	if strings.ContainsFunc(query, func(r rune) bool { return unicode.Is(unicode.Han, r) }) {
		phrase := strings.Join(strings.Fields(strings.ToLower(query)), " ")
		names := compoundName.FindAllString(phrase, 2)
		if len(names) == 1 && len(strings.Fields(names[0])) <= 5 {
			scope.name = names[0]
		}
	}
	scope.transit = transitObject.MatchString(query) &&
		(strings.Contains(query, "在哪") || strings.Contains(query, "哪儿") || strings.Contains(query, "放哪"))
	if previous != "" && (strings.Contains(query, "哪一") || strings.Contains(query, "叫") || strings.Contains(query, "名字")) {
		for _, word := range referenceFillers {
			previous = strings.ReplaceAll(previous, word, " ")
		}
		scope.referents = concepts(previous)
	}
	return scope
}

func (s focusScope) supports(text string) bool {
	if s.role != "" {
		if other := explicitRole(text); other != "" && other != s.role {
			return false
		}
	}
	if s.name != "" && !matchesLabel(text, s.name) {
		return false
	}
	if s.transit && !transitObject.MatchString(text) {
		return false
	}
	return len(s.referents) == 0 || len(matchesIn(text, s.referents)) > 0
}

var clauseIntro = regexp.MustCompile(`^(?:(?:上|本|下|这)(?:个?月|星期|周)|昨天|今天|去年|今年|之前|刚才|上次|我|我们|商量的|确定的|讨论的|提到的|说的|定下的|约好的|的)*`)

// Two requested fields can refer to one named subject. Narrow only when
// two separate records actually corroborate that shared prefix and both
// sides of the conjunction. Otherwise preserve the original selection.
func sharedSubject(query string, rows []string) []string {
	if len(rows) < 2 || strings.Count(query, "和") != 1 || strings.ContainsAny(query, "，,、与或") {
		return rows
	}
	query = strings.TrimRight(strings.Join(strings.Fields(query), ""), "？?。")
	lhs, rhs, _ := strings.Cut(query, "和")
	left := []rune(clauseIntro.ReplaceAllString(lhs, ""))
	if len(left) < 5 || len(left) > 24 || utf8.RuneCountInString(rhs) < 2 ||
		!slices.ContainsFunc(rows, func(row string) bool { return strings.Contains(row, string(left)) }) {
		return rows
	}
	for size := len(left) - 2; size >= 3; size-- {
		prefix := string(left[:size])
		if !slices.ContainsFunc(rows, func(row string) bool {
			return strings.Contains(row, prefix) && strings.Contains(row, rhs) && !strings.Contains(row, string(left))
		}) {
			continue
		}
		var selected []string
		for _, row := range rows {
			if strings.Contains(row, prefix) {
				selected = append(selected, row)
			}
		}
		return selected
	}
	return rows
}

var namedRoles = [][]string{
	{"妈妈", "母亲", "妈"}, {"爸爸", "父亲", "爸"}, {"姐姐", "姐"}, {"妹妹", "妹"},
	{"哥哥", "哥"}, {"弟弟", "弟"}, {"爷爷", "祖父"}, {"奶奶", "祖母"},
	{"儿子"}, {"女儿"}, {"妻子", "老婆"}, {"丈夫", "老公"},
	{"同事"}, {"同学"}, {"朋友"}, {"室友"},
}

// Only infer an actor from a single explicit subject at the start. A
// possessive prefix ("我的母亲") does not turn a relative into the speaker.
func explicitRole(text string) string {
	text = strings.TrimSpace(text)
	for _, prefix := range []string{"请问", "请告诉我", "告诉我", "记得", "之前", "上次"} {
		text = strings.TrimPrefix(text, prefix)
	}
	if strings.HasPrefix(text, "我们") || strings.HasPrefix(text, "我和") {
		return ""
	}
	self := strings.HasPrefix(text, "我")
	if self {
		text = strings.TrimPrefix(strings.TrimPrefix(text, "我"), "的")
	}
	for _, aliases := range namedRoles {
		for _, role := range aliases {
			if strings.HasPrefix(text, role) {
				return aliases[0]
			}
		}
	}
	if self {
		return "我"
	}
	return ""
}
