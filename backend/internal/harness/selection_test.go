package harness

// Experimental selectors live only in the test binary. They receive a query,
// the already authorised text and a scoped lookup, never case IDs or labels.
import (
	"errors"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

var evidenceVariants = []string{"A", "B1", "B2"}

func transformEvidence(variant, query, history string, items []string, lookup lookupFacts) ([]string, []string, error) {
	switch variant {
	case "A":
		return items, items, nil
	case "B1":
		return items, selectEvidence(query, items), nil
	case "B2":
		expanded := expandQuery(query, history)
		if expanded != "" {
			extra, err := lookup(expanded)
			if err != nil {
				return nil, nil, err
			}
			combined := slices.Clone(items)
			for _, value := range extra {
				if !slices.Contains(combined, value) {
					combined = append(combined, value)
				}
			}
			items = combined
			query += " " + expanded
		}
		words := concepts(query)
		properName := latinName.FindString(strings.ToLower(query))
		score := func(s string) int {
			n := len(matchesIn(s, words))
			if properName != "" && strings.Contains(strings.ToLower(s), properName) {
				n += 2
			}
			return n
		}
		// A stable tie keeps prior authority/recency order. Multiword
		// English names need word boundaries (e.g. Key vs Keyboard).
		slices.SortStableFunc(items, func(a, b string) int {
			return score(b) - score(a)
		})
		items = items[:min(4, len(items))]
		return items, selectEvidence(query, items), nil
	default:
		return nil, nil, errors.New("unknown selector")
	}
}

var latinName = regexp.MustCompile("[a-z]{2,}(?: +[a-z]{2,})+")

func expandQuery(query, history string) string {
	switch {
	case strings.Contains(query, "卡") && (strings.Contains(query, "地铁") || strings.Contains(query, "公交")):
		return "交通卡 公交卡 乘车卡"
	case history != "" && (strings.Contains(query, "那家") || strings.Contains(query, "那个") || strings.Contains(query, "上次")):
		chars := []rune(history)
		return string(chars[max(0, len(chars)-48):])
	default:
		return ""
	}
}

var uninformative = strings.Fields("什么 哪里 在哪 哪家 如何 怎么 多少 几点 是谁 是哪 我的 现在 目前 平时 一般 这个 那个 那家 那张 之前 确认 过的 关于 分别 需要 应该 时候 曾经 哪个")

func concepts(query string) []string {
	for _, phrase := range uninformative {
		query = strings.ReplaceAll(query, phrase, " ")
	}
	query = strings.ReplaceAll(query, "习惯", " ")
	seen := map[string]bool{}
	var words []string
	add := func(s string) {
		if s != "" && !seen[s] && !slices.Contains(uninformative, s) {
			seen[s] = true
			words = append(words, s)
		}
	}
	prev := rune(0)
	var latin strings.Builder
	for _, r := range strings.ToLower(query) {
		if unicode.Is(unicode.Han, r) {
			add(latin.String())
			latin.Reset()
			if prev != 0 {
				add(string([]rune{prev, r}))
			}
			prev = r
			continue
		}
		prev = 0
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			latin.WriteRune(r)
		} else {
			add(latin.String())
			latin.Reset()
		}
	}
	add(latin.String())
	if len(words) == 0 {
		add(strings.TrimSpace(query))
	}
	return words
}

func staleForQuestion(query, text string) bool {
	for _, pair := range [][2]string{{"去年", "今年"}, {"上月", "本月"}, {"上周", "本周"}, {"昨天", "今天"}, {"以前", "现在"}} {
		for i := 0; i < 2; i++ {
			want, other := pair[i], pair[1-i]
			if strings.Contains(query, want) && !strings.Contains(query, other) && strings.Contains(text, other) && !strings.Contains(text, want) {
				return true
			}
		}
	}
	return false
}

func matchesIn(text string, words []string) []string {
	var matches []string
	lower := strings.ToLower(text)
	for _, word := range words {
		if strings.Contains(lower, word) {
			if word[0] < '\x80' && !slices.Contains(strings.FieldsFunc(lower, func(r rune) bool {
				return r > 127 || !unicode.IsLetter(r) && !unicode.IsNumber(r)
			}), word) {
				continue
			}
			matches = append(matches, word)
		}
	}
	return matches
}

var protectedDetail = regexp.MustCompile(`[0-9不未无别禁否改仅每元¥年月日时周]|取消|取代|除外|以前|现在|过期`)

// Only discard complete, unrelated sentences at the boundaries. Keep all
// evidence between relevant sentences. Do not cut money, dates or negations.
func compactEvidence(text string, words []string) string {
	if utf8.RuneCountInString(text) <= 140 {
		return text
	}
	first, last, start := -1, 0, 0
	visit := func(end int) {
		clause := text[start:end]
		if len(matchesIn(clause, words)) > 0 || protectedDetail.MatchString(strings.ReplaceAll(clause, "是否", "")) {
			if first < 0 {
				first = start
			}
			last = end
		}
		start = end
	}
	for offset, r := range text {
		if strings.ContainsRune("。！？\n", r) {
			visit(offset + utf8.RuneLen(r))
		}
	}
	if start < len(text) {
		visit(len(text))
	}
	if first < 0 {
		return text
	}
	return text[first:last]
}

func selectEvidence(query string, items []string) []string {
	words := concepts(query)
	multi := strings.ContainsAny(query, "和与、，,") || strings.Contains(query, "分别") || strings.Contains(query, "比较")
	limit := 2
	// With only one shared concept the top hit need not be the relevant
	// one. Do not discard support for other clauses or tied short matches.
	strongest := 0
	for _, text := range items {
		strongest = max(strongest, len(matchesIn(text, words)))
	}
	weak := strongest <= 1
	if multi || weak {
		limit = 4
	}
	var out []string
	seen := map[string]bool{}
	for _, text := range items {
		if len(out) >= limit {
			break
		}
		if staleForQuestion(query, text) {
			continue
		}
		snippet := compactEvidence(text, words)
		if slices.Contains(out, snippet) {
			continue
		}
		hits := matchesIn(snippet, words)
		adds := slices.ContainsFunc(hits, func(term string) bool { return !seen[term] })
		if !weak && len(hits) == 0 && len(items) > 1 {
			continue
		}
		if len(out) > 0 && !adds && !multi && !weak {
			continue
		}
		if multi && strongest == len(words) && len(hits) < strongest {
			continue
		}
		out = append(out, snippet)
		for _, term := range hits {
			seen[term] = true
		}
	}
	return out
}
