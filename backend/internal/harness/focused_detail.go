package harness

import (
	"regexp"
	"strings"
	"unicode/utf8"
)

// Recognize questions with a verifiable answer shape. These cues are only
// evidence selectors. They never supply values to the prompt or modify notes.
type detailField struct {
	question, value, unavailable *regexp.Regexp
	strict                       bool
}

func field(ask, value, missing string, strict bool) detailField {
	return detailField{regexp.MustCompile(ask), regexp.MustCompile(value), regexp.MustCompile(missing), strict}
}

const digits = `[0-9０-９零〇一二三四五六七八九十百千万两]`

var detailFields = []detailField{
	field(`多少(?:钱|元|块)|多贵|(?:票价|价格|费用|收费|价钱|学费|租金|预算).{0,6}(?:多少|几|贵|如何|怎么)`,
		`[￥¥$€£]\s*`+digits+`|`+digits+`\s*(?:元|块|角|美金|美元|欧元|人民币)|免费|免票|不收费|不要钱`,
		`价格|收费|费用|票价|学费|租金|价钱|预算`, true),
	field(`电话|热线|联系方式|手机号码?`,
		`[0-9０-９](?:[-()（） 0-9０-９]{2,19})[0-9０-９]`, `电话|联系|热线|号码`, true),
	field(`几点|什么时刻|开门时间|关门时间|营业时间|出发时间`,
		digits+`\s*(?:点|时|[:：][0-9０-９])|通宵|全天|清晨|傍晚|中午|午夜|正午`, `时间|营业|开门|关门|出发`, true),
	field(`几月|哪(?:个)?月|月份`, digits+`\s*月|本月|当月|这个月|下个月|上个月|[0-9]{4}-[0-9]{2}`, `日期|月份|时间`, true),
	field(`哪年|哪一年|哪天|哪一天|日期|星期几|周几|几号`,
		digits+`\s*[年月日号]|(?:周|星期|礼拜)[一二三四五六日天]|周末|今天|明天|后天|昨天|下周|上周|本月|下月|[0-9]{4}-[0-9]{2}`, `日期|月份|时间|日子`, true),
	field(`什么颜色|哪种颜色|什么色|哪种色|啥颜色|颜色是`,
		`[^颜]色|[红橙黄绿青蓝紫黑白灰棕金银粉褐]的|颜色是`, `颜色|配色`, true),
	field(`哪儿|哪里|在哪|地址|地点|位置|哪条路|哪一层|哪层楼`,
		`地址|位置|位于|在[^于意乎线]|设于|放进|收进|到了|附近|对面|楼[上下]|旁边|入口|门口|路口|楼层|[街路巷弄栋座][0-9一二三四五六七八九十]|[东南西北]门`, `地点|地址|位置`, false),
	field(`怎么(?:走|坐车|去|到|过去)|乘什么|坐什么|交通方式`,
		`乘坐|换乘|乘车|坐[车船]|搭乘|搭车|地铁|公交|班车|骑车|步行|开车|打车|自驾|高铁|火车|轮渡|渡轮|转车`, `路线|交通`, false),
	field(`哪本|哪一本|书名|叫什么书|片名|电影名|哪部`, `《[^》]+》|书名|片名`, `书名|片名`, false),
}

var absentDetail = regexp.MustCompile(`未定|没定|未确定|没确定|暂未|未公布|未提供|没公布|没提供|未知|还没有|没有记录|不清楚|待定|未记录|不确定|已取消|暂停营业`)
var openQuestion = regexp.MustCompile(`几点|哪儿|哪里|在哪|多少|什么|哪天|哪月|几月|几号|怎么|哪种|周几|星期几|如何|啥|哪本|哪部|哪个|叫啥|谁|几时|日期|地址|电话号码|颜色|费用|价格|时间|地点|位置`)
var ambiguousClause = regexp.MustCompile(`以及|并且|分别|比较|还是|或者|同时|各自|[和与及、，,;；\n]`)
var repeatedName = regexp.MustCompile(`[\p{Han}]{3,}`)

// Only use a subject that occurs verbatim in the question and in several
// competing notes. A near-match cannot fill a missing field for this subject.
// Avoid treating a shared suffix such as "营业时间" as the name of a place.
func detailGroup(query string, rows []string) []string {
	if len(rows) < 3 {
		return rows
	}
	topic := clauseIntro.ReplaceAllString(query, "")
	if where := openQuestion.FindStringIndex(topic); where != nil {
		topic = topic[:where[0]]
	}
	head := []rune(repeatedName.FindString(topic))
	for n := min(10, len(head)); n >= 3; n-- {
		key := string(head[:n])
		var group []string
		for _, row := range rows {
			if strings.Contains(row, key) {
				group = append(group, row)
			}
		}
		if len(group) >= 2 {
			return group
		}
	}
	return rows
}

func selectDetail(query string, rows []string) []string {
	if len(rows) == 0 || utf8.RuneCountInString(query) > 96 || ambiguousClause.MatchString(query) {
		return rows
	}
	var kind *detailField
	for i := range detailFields {
		if detailFields[i].question.MatchString(query) {
			if kind != nil {
				return rows
			}
			kind = &detailFields[i]
		}
	}
	if kind == nil {
		return rows
	}
	group := detailGroup(query, rows)
	var selected, compatible []string
	for _, row := range group {
		if inconsistentDetail(query, row) {
			continue
		}
		compatible = append(compatible, row)
		if kind.value.MatchString(row) || kind.unavailable.MatchString(row) && absentDetail.MatchString(row) {
			selected = append(selected, row)
		}
	}
	if len(selected) > 0 || kind.strict {
		return selected
	}
	return compatible
}

// Exclude a directly opposed attribute only when both sides specify it.
// A note containing both hours or several fees may still answer the query.
var detailAlternatives = [][]*regexp.Regexp{
	{regexp.MustCompile("门票|票价|入场|进场"), regexp.MustCompile("停车|车位"), regexp.MustCompile("课程费|学费"), regexp.MustCompile("房费|住宿费"), regexp.MustCompile("押金|保证金")},
	{regexp.MustCompile("开门|开馆|开店|开始营业"), regexp.MustCompile("关门|闭馆|关店|打烊|停止营业")},
	{regexp.MustCompile("上午|早上|早晨|清晨"), regexp.MustCompile("下午|午后"), regexp.MustCompile("傍晚|晚上|夜里"), regexp.MustCompile("中午|正午")},
}

func inconsistentDetail(query, text string) bool {
	for _, group := range detailAlternatives {
		a, b := 0, 0
		for i, cue := range group {
			if cue.MatchString(query) {
				a |= 1 << i
			}
			if cue.MatchString(text) {
				b |= 1 << i
			}
		}
		if a != 0 && b != 0 && a&b == 0 {
			return true
		}
	}
	return false
}
