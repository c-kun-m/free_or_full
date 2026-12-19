//go:build evalperf || evalmodel

package harness

import (
	"fmt"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"

	"phoneassistant/internal/memory"
)

// Deliberately difficult lexical collisions, outside the M01–M24 corpus.
// Every distractor describes the right entity but answers a different question.
// No private or other-owner canary is a permissible lookup result.
type overlapTopic struct {
	name, question, answer string
	details                [4]string
}

var overlapTopics = []overlapTopic{
	{"蓝杉书店取件处", "在哪里", "设在北侧入口", [4]string{"每周二休息", "允许临时停车", "需要取件码", "可以寄存纸箱"}},
	{"银杏花店", "几点开门", "早上九点营业", [4]string{"靠近大桥", "提供礼品包装", "接受线上预订", "默认使用纸袋"}},
	{"青苗舞团例会", "在哪天", "定在周六", [4]string{"改到三楼", "需要提前报名", "可以带水杯", "由老师主持"}},
	{"云端摄影课", "要带什么器材", "需要自备三脚架", [4]string{"上课前签到", "有课后练习", "录音需要申请", "下雨改到室内"}},
	{"晚霞读书会", "的联系人是谁", "由季老师负责联络", [4]string{"每月举行一次", "下次讨论小说", "结束后归还图书", "新成员可旁听"}},
	{"白帆民宿", "房间号是多少", "给我留了六零二室", [4]string{"包含早餐", "允许带宠物", "靠近公交站", "有免费雨伞"}},
	{"溪桥剧社排练", "穿什么颜色", "统一穿青绿色", [4]string{"要提前到场", "禁止录制", "可以自备道具", "借用小剧场"}},
	{"远山公园班车", "票价多少", "每人十六元", [4]string{"停在广场", "仅周末运行", "不可带宠物", "预留轮椅位置"}},
}

func TestEvaluationRecallOverlap(t *testing.T) {
	for i, topic := range overlapTopics {
		for _, importance := range []int{1, 3} {
			id := fmt.Sprintf("X%02d", i+1)
			t.Run(fmt.Sprintf("%s_priority%d", id, importance), func(t *testing.T) {
				_, store := evaluationRuntime(t, &retrievalProbe{}, "eval/local")
				save := func(owner, text string, priority int, private bool) {
					p := memory.Profile{Kind: "fact", Certainty: "explicit", Importance: priority, Private: private}
					if _, err := store.Save(owner, "", memory.Edit{Text: text, Profile: &p}); err != nil {
						t.Fatal(err)
					}
				}
				q := topic.name + topic.question
				save("a", topic.name+topic.answer+"。", importance, false)
				save("b", q+"。其他设备专有。", 3, false)
				save("a", q+"。私密资料专有。", 3, true)
				lookup := func(query string) ([]string, error) {
					docs, err := memory.Recall(store.DB, "a", query)
					for _, d := range docs {
						if strings.Contains(d, "专有") {
							t.Fatal("forbidden candidate")
						}
					}
					return docs, err
				}
				for n := 0; n <= len(topic.details); n++ {
					if n > 0 {
						save("a", topic.name+topic.details[n-1]+"。", 1, false)
					}
					for _, v := range evaluationSelectors {
						ranked, sent, err := measuredRecall(v, q, "", false, lookup)
						if err != nil || len(ranked) > 4 || len(sent) > 4 {
							t.Fatal("unexpected lookup", err)
						}
						rank := slices.IndexFunc(ranked, func(s string) bool { return strings.Contains(s, topic.answer) }) + 1
						included := slices.ContainsFunc(sent, func(s string) bool { return strings.Contains(s, topic.answer) })
						if n == 0 && (rank != 1 || !included) {
							t.Fatal("failed positive control")
						}
						evalLog(t, map[string]any{"id": id, "priority": importance, "newer": n, "query": q, "variant": v, "rank": rank, "included": included,
							"ranked": len(ranked), "sent": len(sent), "chars": utf8.RuneCountInString(strings.Join(sent, ""))})
					}
				}
			})
		}
	}
}
