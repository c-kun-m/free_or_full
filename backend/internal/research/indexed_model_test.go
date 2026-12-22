//go:build evalmodel

package research

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/localrag"
)

// Independent synthetic public documents. Report all outcomes, including
// negatives, without tuning the personal-memory thresholds to these samples.
func TestInstalledLibraryModel(t *testing.T) {
	root := os.Getenv("PA_RAG_DIR")
	if root == "" {
		t.Skip("requires verified offline models")
	}
	worker, err := localrag.Open(t.Context(), root)
	if err != nil {
		t.Fatal(err)
	}
	defer worker.Close()
	dir := t.TempDir()
	docs := map[string]string{
		"天文馆.md":   "# 星桥天文馆\n## 入场\n儿童团体从北侧检票口集合。\n## 看星星\n屋顶观测台只在周五夜间开放，下雨暂停。",
		"城市骑行.txt": "林溪绿道的共享单车可以在码头还车，停车区就在售票处旁边。",
		"公园指南.md":  "# 松涛公园\n## 温室\n玻璃花房禁止带宠物进入。\n## 湖畔\n" + strings.Repeat("湖岸铺有青砖，沿水边可以观赏荷花。", 39) + "轮椅通行的无障碍坡道位于东门。",
		"会场指南.md":  "# 公益报告会\n签到台在一层大堂。\n## 设备故障\n投影仪没有信号时，请先切换到二号输入源。",
		"气象站.txt":  "风速观测仪器编号 WX782，备件保存在科学馆二楼的蓝色工具箱内。",
		"巴士.txt":   "低地板接驳车每隔半小时发一班。最后一班在傍晚六点离开山脚。",
		"借阅.md":    "# 林溪图书馆\n## 办理续借\n借阅到期前可在小程序申请延长十四天。\n## 归还\n自助还书箱位于南门。",
		"香草种植.txt": "薄荷适合放在明亮通风的位置，保持土壤微湿，避免长时间积水。",
	}
	for name, body := range docs {
		put(t, dir, name, body)
	}
	put(t, dir, ".hidden.md", "隐藏内容不可提供给检索模型")
	put(t, dir, "设备.md", "风速观测仪器编号 WX782，错误备件说明。\npassword = example")
	l := library(t, dir)
	l.EnableIndex(worker)
	questions := []struct{ query, file, fragment string }{
		{"星桥天文馆儿童团体从哪里入场", "天文馆.md", "北侧检票口"},
		{"天文馆屋顶观测台什么时候开放", "天文馆.md", "周五夜间"},
		{"林溪绿道的共享单车可以在哪还车", "城市骑行.txt", "码头"},
		{"松涛公园轮椅通行的无障碍坡道在哪", "公园指南.md", "东门"},
		{"投影仪没有信号怎么处理", "会场指南.md", "二号输入源"},
		{"编号 WX782 的备件放在哪里", "气象站.txt", "蓝色工具箱"},
		{"坐大巴去山上最晚几点出发", "巴士.txt", "傍晚六点"},
		{"借来的书来不及看完还能多留多久", "借阅.md", "十四天"},
		{"带狗去看这些养在玻璃房里的花行不行", "公园指南.md", "禁止带宠物"},
		{"种盆薄荷浇水时要注意什么", "香草种植.txt", "避免长时间积水"},
		{"晚上想看星空遇到雨天怎么办", "天文馆.md", "下雨暂停"},
		{"会议开始之前在哪儿登记到场", "会场指南.md", "一层大堂"},
		{"天文馆成人票每张多少钱", "", ""},
		{"公园自行车可以骑到几点", "", ""},
		{"公益报告会的主讲人叫什么名字", "", ""},
		{"地铁月票如何退款", "", ""},
	}
	type totals struct{ correct, wrong, extra int }
	var base, indexed totals
	var first IndexedResult
	started := time.Now()
	for j, q := range questions {
		lex := lookup(t, l, q.query)
		semantic, err := l.SearchIndexed(t.Context(), q.query)
		if err != nil || !strings.Contains(semantic.Notice, "本次使用本地混合检索") || !semantic.Check(t.Context()) {
			t.Fatal("unexpected fallback or stale index", j, err)
		}
		if j == 0 {
			first = semantic
		}
		for typ, hits := range [][]Hit{lex, semantic.Hits} {
			score := []*totals{&base, &indexed}[typ]
			found := false
			for _, h := range hits {
				body, ok := docs[h.Title]
				if typ == 0 {
					body = strings.Join(strings.Fields(body), " ")
				} // legacy search folds white space
				if !ok || h.Snippet == "" || !strings.Contains(body, h.Snippet) {
					t.Fatal("source outside approved documents", j, typ)
				}
				if h.Title == q.file && strings.Contains(h.Snippet, q.fragment) {
					found = true
				} else {
					score.extra++
				}
			}
			if q.file == "" && len(hits) > 0 {
				score.wrong++
			}
			if found {
				score.correct++
			}
			t.Logf("question=%02d route=%d found=%t returned=%d", j+1, typ, found, len(hits))
		}
	}
	t.Logf("library positive=12 negative=4 lexical_hit=%d lexical_false=%d lexical_extra=%d hybrid_hit=%d hybrid_false=%d hybrid_extra=%d elapsed=%s", base.correct, base.wrong, base.extra, indexed.correct, indexed.wrong, indexed.extra, time.Since(started))
	if indexed.correct == 0 {
		t.Fatal("no usable evidence")
	}
	if err = os.Remove(filepath.Join(dir, "天文馆.md")); err != nil {
		t.Fatal(err)
	}
	if first.Check(t.Context()) {
		t.Fatal("source remained valid after removal")
	}
	next, err := l.SearchIndexed(t.Context(), questions[0].query)
	if err != nil || !next.Check(t.Context()) {
		t.Fatal(err)
	}
	for _, h := range next.Hits {
		if h.Title == "天文馆.md" {
			t.Fatal("removed source returned")
		}
	}
}
