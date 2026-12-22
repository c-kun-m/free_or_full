package retrieval

import (
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

var (
	person      = regexp.MustCompile(`(?:我(?:的)?)?(父亲|母亲|爸爸|妈妈|爸|妈|爷爷|奶奶|外公|外婆|姐姐|哥哥|妹妹|弟弟|同事|同学|朋友|室友|邻居|妻子|丈夫|女儿|儿子)|我(?:的)?([哥姐弟妹])`)
	asksPrice   = regexp.MustCompile(`多少钱|多少元|怎么计费|如何收费|(?:费用|票价|售价|单价|价格|价钱|车费|收费|租金|学费|营业额)(?:是|为|有)?多少`)
	givesPrice  = regexp.MustCompile(`[¥￥$€£]|免费|免收|不收费|不用钱|[零〇一二三四五六七八九十百千万两0-9０-９](?:万|千)?(?:元|圆|角|块|分(?:钱|/|每)|美元|欧元|人民币)`)
	asksClose   = regexp.MustCompile(`(?:几点|何时|什么时候)(?:结束|关门|打烊|闭馆|停止)|(?:营业|开放|服务)到几点`)
	openingOnly = regexp.MustCompile(`开门|开馆|开始|起售|起供应|(?:点|时|半)营业`)
	closing     = regexp.MustCompile(`结束|打烊|关门|停止|闭馆|闭店|截至|截止|收市|到|至|[-~～]`)
	uncertain   = regexp.MustCompile(`(?:时间|日期|名字|价格|费用|地点|号码|结果)(?:暂时|目前|还)?(?:未定|没定|没确认|未确认|不清楚|不知道|待定)`)
	asksValue   = regexp.MustCompile(`哪天|几号|几点|多少|叫什么|是什么|在哪|是谁|何时`)
)

// Avoid pinning a comparison to only one subject, time or expected unit.
func multiQuestion(query string) bool {
	return strings.ContainsAny(query, "、，,") || strings.Count(query, "？")+strings.Count(query, "?") > 1 ||
		strings.Contains(query, "分别") || strings.Contains(query, "哪些") || strings.Contains(query, "比较") ||
		strings.Contains(query, "对比") || strings.Contains(query, "以及") || strings.Contains(query, "与") ||
		strings.Contains(query, "和")
}

func role(text string) string {
	m := person.FindStringSubmatch(text)
	if len(m) == 0 {
		return ""
	}
	s := m[1] + m[2]
	switch s {
	case "爸", "父亲":
		return "爸爸"
	case "妈", "母亲":
		return "妈妈"
	case "哥", "姐", "弟", "妹":
		return s + s
	}
	return s
}

// Discover repeated entity names in the user's own sources. A shared prefix
// is an anchor only with two independent sources, a matching question and
// an actual near collision (same prefix or suffix with a different name).
// A free paraphrase with no such conflict is left to the dense retriever.
func entityAnchor(query string, ranked []Hit, passages []Passage) string {
	type prefix struct {
		count   int
		next    rune
		diverse bool
	}
	counts := map[string]prefix{}
	for _, h := range ranked {
		p := passages[h.Index]
		// At most one first passage per document contributes support.
		if p.Part != 0 {
			continue
		}
		text := []rune(p.Text)
		for j, c := range text {
			if j >= 10 || !unicode.Is(unicode.Han, c) || strings.ContainsRune("我你他的有是给在了从把要能可以", c) {
				break
			}
			if j < 2 {
				continue
			}
			key := string(text[:j+1])
			pos := strings.Index(query, key)
			if pos < 0 || utf8.RuneCountInString(query[:pos]) > 8 {
				continue
			}
			var next rune
			if j+1 < len(text) {
				next = text[j+1]
			}
			v := counts[key]
			if v.count > 0 && v.next != next {
				v.diverse = true
			}
			v.count++
			v.next = next
			counts[key] = v
		}
	}
	// Prefer broad support over a longer shared modifier such as a date,
	// quantity or activity. Require different continuation characters.
	best := ""
	support := 1
	place := false
	for key, v := range counts {
		last, _ := utf8.DecodeLastRuneInString(key)
		// A common venue suffix gives a more precise boundary than a
		// coincidental extra word or a shared date after the name.
		named := strings.ContainsRune("馆园场校站院厅店社局屋楼厂队岛村巷课团展营所部城铺吧", last) || strings.HasSuffix(key, "中心")
		if v.count < 2 || !named && (!v.diverse || place) {
			continue
		}
		if named && !place || v.count > support || v.count == support && (len(key) > len(best) || len(key) == len(best) && key < best) {
			best, support, place = key, v.count, named
		}
	}
	return best
}

func conflictingEntity(anchor, text string) bool {
	if anchor == "" || strings.Contains(text, anchor) {
		return false
	}
	chars := []rune(anchor)
	return strings.Contains(text, string(chars[:2])) || strings.Contains(text, string(chars[len(chars)-2:]))
}

// Apply conservative consistency checks before reranking, without providing
// the scorer any further records, labels or account metadata.
func consistent(r Request, ranked []Hit) []Hit {
	if !r.Personal || multiQuestion(r.Query) {
		if r.Accept != nil {
			return slices.DeleteFunc(ranked, func(h Hit) bool { return !r.Accept(r.Passages[h.Index].Text) })
		}
		return ranked
	}
	anchor := entityAnchor(r.Query, ranked, r.Passages)
	who := role(r.Query)
	firstPerson := strings.Contains(r.Query, "我")
	hasRole := who != "" && slices.ContainsFunc(ranked, func(h Hit) bool { return role(r.Passages[h.Index].Text) == who })
	price := asksPrice.MatchString(r.Query)
	closeTime := asksClose.MatchString(r.Query)
	value := asksValue.MatchString(r.Query)
	return slices.DeleteFunc(ranked, func(h Hit) bool {
		text := r.Passages[h.Index].Text
		if r.Accept != nil && !r.Accept(text) || conflictingEntity(anchor, text) {
			return true
		}
		if firstPerson || who != "" {
			about := role(text)
			if about != "" && about != who && !strings.Contains(text, "我们") || hasRole && about != who {
				return true
			}
		}
		return price && (!givesPrice.MatchString(text) || strings.Contains(text, "押金") && !strings.Contains(r.Query, "押金") && !strings.Contains(text, "租金")) ||
			closeTime && openingOnly.MatchString(text) && !closing.MatchString(text) ||
			value && uncertain.MatchString(text)
	})
}
