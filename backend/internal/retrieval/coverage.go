package retrieval

import (
	"math/bits"
	"regexp"
	"strings"
	"unicode/utf8"
)

// A Chinese short-answer question can ask for two different properties of
// one named event. A cross-encoder scoring an individual passage against
// the entire question can penalize a correct answer to just one part.
// These are literal cues, never answers, and never input to either model.
type detail uint8

const (
	clockDetail detail = 1 << iota
	dateDetail
	priceDetail
	placeDetail
	durationDetail
	personDetail
	itemDetail
)

var fields = [...]struct {
	kind       detail
	ask, value *regexp.Regexp
}{
	{clockDetail, regexp.MustCompile(`几点|时刻|时间|何时|什么时候`),
		regexp.MustCompile(`[零〇一两二三四五六七八九十0-9０-９](?:点|时(?:整|半|[0-9一二三四五六七八九十])|[:：][0-5][0-9])|凌晨|上午|中午|下午|晚上|清晨|傍晚`)},
	{dateDetail, regexp.MustCompile(`哪一天|哪天|几号|几日|日期|星期几|周几`),
		regexp.MustCompile(`(?:星期|周|礼拜)[一二三四五六日天末]|[一二三四五六七八九十0-9０-９](?:日|号)|今天|明天|后天`)},
	{priceDetail, regexp.MustCompile(`多少钱|多少元|费用|票价|价格|怎么计费|如何计费|怎么收费|收费多少|月费|报名费|入场费`), givesPrice},
	{placeDetail, regexp.MustCompile(`在哪|到哪|哪里|哪儿|何处|地点|地址|位置|哪个(?:门|厅|馆|入口|出口|场)`),
		regexp.MustCompile(`地点|地址|位置|场地|集合点|位于|靠近|(?:在|去|从|到|是)[^，。！？,]{1,20}(?:门|口|路|街|站|旁|侧|楼|馆|室|台|厅|场|院|园|区|店|号|处|层|集合|报到|上车|上船|举办|举行)`)},
	{durationDetail, regexp.MustCompile(`多久|多长时间|时长|几天|几小时|几分钟`),
		regexp.MustCompile(`[半零一两二三四五六七八九十百0-9０-９](?:个半|个)?(?:小时|钟头|分钟|天|周|晚)`)},
	{personDetail, regexp.MustCompile(`谁|哪位|联系人|带队人|老师叫`),
		regexp.MustCompile(`主讲|老师|教练|教授|带队|领队|主持|联系人|接待|负责|对接|指导|授课|先生|女士`)},
	{itemDetail, regexp.MustCompile(`带什么|带哪些|哪些材料|穿什么`),
		regexp.MustCompile(`自带|要带|携带|穿好|穿着|建议穿|请带|带上|带好`)},
}

var (
	unknownValue    = regexp.MustCompile(`(?:不|没|未)(?:确定|提供|详|知道|公布|安排|决定)|待(?:定|通知|确认)|另行通知|禁止|取消`)
	compareSubjects = regexp.MustCompile(`对比|比较|各自|分别|两家|两个|各是|哪个更|哪家`)
	extraFee        = regexp.MustCompile(`寄存|押金|保证金|停车|另付|另收|租赁|纪念品|摊位|加收`)
)

func askedDetails(q string) detail {
	var requested detail
	for _, field := range fields {
		if field.ask.MatchString(q) {
			requested |= field.kind
		}
	}
	if strings.Contains(q, "多长时间") && !strings.Contains(q, "几点") {
		requested &^= clockDetail
	}
	return requested
}

func suppliedDetails(q, text string, requested detail) detail {
	if uncertain.MatchString(text) || unknownValue.MatchString(text) {
		return 0
	}
	var found detail
	for _, field := range fields {
		if requested&field.kind == 0 || !field.value.MatchString(text) {
			continue
		}
		switch field.kind {
		case priceDetail:
			if fee := extraFee.FindString(text); fee != "" && !strings.Contains(q, fee) {
				continue
			}
		case clockDetail:
			if asksClose.MatchString(q) && openingOnly.MatchString(text) && !closing.MatchString(text) {
				continue
			}
		}
		found |= field.kind
	}
	return found
}

func differentName(query, anchor, text string) bool {
	if !conflictingEntity(anchor, text) {
		return false
	}
	// An explicit comparison can mention two similar names. Preserve
	// both if the beginning of this name also occurs in the question.
	initial := []rune(text)
	return len(initial) >= 3 && !strings.Contains(query, string(initial[:3]))
}

// Only consider complementary evidence from the same, repeatedly named
// subject. Never turn an abstention into disclosure, change the first hit,
// reissue a query, look outside the paired batch, or fill a fixed quota.
func completeDetails(r Request, ranked, chosen []Hit) []Hit {
	if !r.Personal || !r.OnePerSource || r.Limit < 2 || len(chosen) == 0 || len(ranked) < 2 ||
		chosen[0].PairScore < 1.5 || chosen[0].CodeRequired || compareSubjects.MatchString(r.Query) {
		return chosen
	}
	needs := askedDetails(r.Query)
	if bits.OnesCount8(uint8(needs)) != 2 {
		return chosen
	}
	anchor := entityAnchor(r.Query, ranked, r.Passages)
	if utf8.RuneCountInString(anchor) < 3 {
		return chosen
	}
	first := r.Passages[chosen[0].Index]
	if !strings.HasPrefix(first.Text, anchor) {
		return chosen
	}
	got := suppliedDetails(r.Query, first.Text, needs)
	if got == 0 || got == needs {
		return chosen
	}
	missing := needs &^ got
	// If the first answer already has company, only drop a conflicting
	// namesake when the remaining items still cover both properties.
	if len(chosen) > 1 {
		keep := make([]Hit, 0, len(chosen))
		covered := got
		for _, h := range chosen {
			text := r.Passages[h.Index].Text
			if differentName(r.Query, anchor, text) {
				continue
			}
			if strings.HasPrefix(text, anchor) {
				covered |= suppliedDetails(r.Query, text, needs)
			}
			keep = append(keep, h)
		}
		if covered == needs {
			return keep
		}
		return chosen
	}
	// Require positive support from both independent routes and the
	// cross-encoder. Reject two plausible answers to the same missing field.
	var extra *Hit
	for i := range ranked {
		h := &ranked[i]
		p := r.Passages[h.Index]
		if p.Source == first.Source || h.PairScore <= 0 || h.WordRank == 0 || h.VectorRank == 0 ||
			h.CodeRequired || p.Part != 0 || !strings.HasPrefix(p.Text, anchor) ||
			utf8.RuneCountInString(p.Text) > 80 || strings.ContainsAny(strings.TrimRight(p.Text, "。.!！"), "\n。！？?!") ||
			role(p.Text) != role(first.Text) || suppliedDetails(r.Query, p.Text, needs) != missing {
			continue
		}
		if extra != nil {
			return chosen
		}
		extra = h
	}
	if extra != nil {
		return append(chosen, *extra)
	}
	return chosen
}
