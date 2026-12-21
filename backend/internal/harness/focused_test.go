package harness

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

func focusBodyOnly(query, previous string, lookup lookupFacts) ([]string, error) {
	return focusEvidence(query, previous, lookup, func(string) ([]string, error) { return nil, nil })
}

// These are separate from the historical M01-M24 retrieval benchmark.
// Each row fixes the full set of permitted excerpts, including negative controls.
func TestFocusedIndependentQuestions(t *testing.T) {
	type sample struct {
		name, query string
		keep, drop  []string
	}
	cases := []sample{
		{"mixed periods", "上星期排练在几楼", []string{"上周排练在五楼。"}, []string{"下星期排练在二楼。", "本周排练在四楼。"}},
		{"period comparison", "比较今年和去年场租", []string{"去年场租两千元。", "今年场租两千五百元。"}, []string{"明年场租三千元。"}},
		{"same record spans two periods", "本月剪辑预算", []string{"上个月到这个月剪辑预算从三千调到四千。"}, []string{"下月剪辑预算是五千。"}},
		{"missing period", "去年读书展的地址", nil, []string{"今年读书展在东区。", "明年读书展在南区。"}},
		{"late pickup", "明日取件时间", []string{"明天取件时间是下午三点。"}, []string{"今日取件时间是早上。"}},
		{"locker identifier", "我的储物柜编号是多少", []string{"储物柜编号是北区 B-70。"}, []string{"我的储物柜要换锁。", "我的会员卡号是 XX9。"}},
		{"letter code", "我的座位号", []string{"我的座位是 A27。"}, []string{"我的座位靠走廊。", "我的座椅明天送达。"}},
		{"negative identifier", "会员编号是什么", []string{"会员编号还没有分配。"}, []string{"会员服务周日暂停。"}},
		{"unrelated department", "我的排队号码是多少", nil, []string{"排队服务台在东侧。", "我的手表编号是 Q6。"}},
		{"room code", "我的房间号是多少", []string{"房间是三零二。"}, []string{"房间每晚都要通风。"}},
		{"identifier at wrong time", "上周的预约编号是多少", []string{"上星期的预约编号是 K7。"}, []string{"下星期预约编号变成了 J9。"}},
		{"different field", "我的工单编号", nil, []string{"工单由服务组处理。", "我们有工牌编号。"}},
		{"schedule is not identifier", "图书节在几号", []string{"图书节在周三。"}, nil},
		{"distinct tied facts", "剧院售票处在哪里，几点关门", []string{"剧院售票处在东侧。", "剧院售票处晚上八点关门。"}, nil},
		{"allow one Chinese word", "球", []string{"球拍放在衣柜。"}, nil},
		{"retain negation", "送货要求是什么", []string{"送货要求是不要放在前台，改放侧门。"}, nil},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			calls := 0
			got, err := focusBodyOnly(c.query, "", func(string) ([]string, error) {
				calls++
				return append(slices.Clone(c.drop), c.keep...), nil
			})
			if err != nil || calls != 1 || len(got) != len(c.keep) {
				t.Fatalf("calls=%d received=%v expected=%v error=%v", calls, got, c.keep, err)
			}
			for _, s := range c.keep {
				if !slices.Contains(got, s) {
					t.Fatalf("dropped %q", s)
				}
			}
		})
	}
}

func TestFocusedOnlyOnePreviousUserTurnAndBoundedReads(t *testing.T) {
	previous := "我准备去修理雨伞。"
	requests := []string{}
	snippets, err := focusBodyOnly("那家铺子叫什么？", previous, func(q string) ([]string, error) {
		requests = append(requests, q)
		if q == previous {
			return []string{"修理雨伞的是银杏手作。"}, nil
		}
		return nil, nil
	})
	if err != nil || !slices.Equal(requests, []string{"那家铺子叫什么？", previous}) || !slices.Equal(snippets, []string{"修理雨伞的是银杏手作。"}) {
		t.Fatal(err, requests, snippets)
	}
	for _, prior := range []string{strings.Repeat("展览", 200), "密码是 12345678"} {
		n := 0
		_, err = focusBodyOnly("那个展位叫什么", prior, func(q string) ([]string, error) { n++; return nil, nil })
		if err != nil || n != 1 {
			t.Fatal("unexpected expansion", n, err)
		}
	}
	_, err = focusBodyOnly("任意问题", "", func(q string) ([]string, error) { return nil, context.Canceled })
	if !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}

func TestFocusedHardNegatives(t *testing.T) {
	cases := []struct{ q, keep, distraction string }{
		{"我的储物柜编号", "储物柜是 C-23。", "储物柜每小时 3 元。"},
		{"排队号码是什么", "排队号码为 107。", "排队从 08:00 开始。"},
		{"我的房间号", "房间是五零六。", "房间最多可容纳 2 人。"},
		{"我的工位号", "工位 AB-35。", "工位管理处在 3 号楼。"},
		{"订单编号是多少", "订单编号是 B310。", "订单 30 元包邮。"},
		{"我的座位号", "座位是 E17。", "座位需在 14:00 前确认。"},
		{"我的工作室钥匙放在哪里", "工作室钥匙在窗边。", "我的兴趣是看电影。"},
		{"我通常早餐吃什么", "早餐吃豆浆和包子。", "不要问晚饭吃什么。"},
		{"我平时用什么颜料", "颜料选水彩。", "我平时骑自行车回家。"},
		{"我的演讲地点在哪里", "演讲地点在西楼。", "我的身高 175 厘米。"},
		{"我应该带什么饮品", "饮品是冷泡茶。", "我应该早点睡。"},
		{"什么时候去练游泳", "游泳在周三。", "什么时候买椅子要看情况。"},
	}
	for _, c := range cases {
		t.Run(c.q, func(t *testing.T) {
			got, err := focusBodyOnly(c.q, "", func(string) ([]string, error) { return []string{c.distraction, c.keep}, nil })
			if err != nil || !slices.Equal(got, []string{c.keep}) {
				t.Errorf("unrelated number or generic match kept: %q", got)
			}
		})
	}
}

func TestFocusedRuntimeAndGuard(t *testing.T) {
	const model = "deepseek/offline-only"
	p := &focusSpy{}
	rt, store := evaluationRuntime(t, p, model)
	remember := func(text string, private bool) memory.Entry {
		t.Helper()
		e, err := store.Save("a", "", memory.Edit{Text: text, Profile: &memory.Profile{Kind: "fact", Certainty: "explicit", Importance: 1, Private: private}})
		if err != nil {
			t.Fatal(err)
		}
		return e
	}
	public := remember("本周保管箱编号是 A031。", false)
	remember("下周保管箱编号是 A990。", false)
	remember("本周保管箱编号是 PRIVATE-32。", true)
	cmd := storage.Command{RequestID: "focus", ModelID: model, Prompt: "本周保管箱编号是多少", UseMemory: true, FocusedMemory: true}
	accepted, err := rt.Submit("a", "chat", cmd)
	if err != nil {
		t.Fatal(err)
	}
	final := waitRecord(t, rt, accepted.ID, 3*time.Second)
	if final.Status != "succeeded" || final.RecallRoute != "focused" || !strings.Contains(final.Output, "A031") || strings.Contains(final.Output, "A990") || strings.Contains(final.Output, "PRIVATE") {
		t.Fatalf("wrong results %v %q", final.RecallRoute, final.Output)
	}
	guard := rt.memoryGuard(t.Context(), "a", cmd.Prompt, nil, false, "focused", []string{public.Text})
	if p.calls != 1 || !p.authorized || !guard() {
		t.Fatal("missing pre-send recheck")
	}
	if _, err = store.Manage("a", public.ID, memory.Manage{Version: public.Version, Action: "archive"}); err != nil {
		t.Fatal(err)
	}
	if guard() {
		t.Fatal("archived evidence passed recheck")
	}
	same, err := rt.Submit("a", "chat", cmd)
	if err != nil || same.ID != accepted.ID || p.calls != 1 {
		t.Fatal("replay charged a second turn")
	}
	cmd.FocusedMemory = false
	if _, err = rt.Submit("a", "chat", cmd); !errors.Is(err, ErrConflict) {
		t.Fatal("request ID did not bind memory consent", err)
	}
}

type focusSpy struct {
	calls      int
	authorized bool
}

func (p *focusSpy) Generate(_ context.Context, in Input, emit func(string) error) (Response, error) {
	p.calls++
	p.authorized = in.MemoryAllowed != nil && in.MemoryAllowed()
	return Response{}, emit(in.Prompt)
}

func TestFocusedCannotBypassExistingMemoryConsent(t *testing.T) {
	const recipient = "deepseek/offline-only"
	p := &focusSpy{}
	rt, store := evaluationRuntime(t, p, recipient)
	for _, misconfigured := range []storage.Command{
		{RequestID: "missing", FocusedMemory: true},
		{RequestID: "temporary", FocusedMemory: true, UseMemory: true, Temporary: true},
		{RequestID: "also-embedding", FocusedMemory: true, UseMemory: true, EmbeddingModel: "ollama/other"},
	} {
		misconfigured.Prompt = "衣柜在哪"
		misconfigured.ModelID = recipient
		if _, err := rt.Submit("a", "chat", misconfigured); !errors.Is(err, ErrInvalid) {
			t.Fatal("should reject incompatible consent", err)
		}
	}
	if p.calls != 0 {
		t.Fatal("unauthorized generation")
	}
	seedMemoryCase(t, store, memoryCase{ID: "scope", Query: "衣柜在哪", Documents: []evalDocument{
		{Key: "ok", Text: "衣柜在卧室。"},
		{Key: "private", Text: "衣柜在私人房间。", State: "private"},
		{Key: "local", Text: "衣柜在本地房间。", State: "local"},
		{Key: "archive", Text: "衣柜在旧房间。", State: "archive"},
		{Key: "expired", Text: "衣柜在过去的房间。", State: "expired"},
		{Key: "other", Text: "衣柜在另一设备。", State: "other"},
		{Key: "draft", Text: "衣柜在未确认记录。", State: "pending"},
	}})
	actual, err := rt.recallFocused(t.Context(), "a", "衣柜在哪", nil, false)
	if err != nil || !slices.Equal(actual, []string{"衣柜在卧室。"}) {
		t.Fatal("scope leak", actual, err)
	}
	local, err := rt.recallFocused(t.Context(), "a", "衣柜在哪", nil, true)
	if err != nil || len(local) != 3 || !slices.Contains(local, "衣柜在私人房间。") || !slices.Contains(local, "衣柜在本地房间。") {
		t.Fatal("local-only positive control failed", local, err)
	}
	canceled, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := rt.recallFocused(canceled, "a", "衣柜在哪", nil, false); !errors.Is(err, context.Canceled) {
		t.Fatal("canceled turn kept retrieving", err)
	}
}

func TestFocusedIgnoresAssistantTextAndRejectsOverlongQueries(t *testing.T) {
	rt, store := evaluationRuntime(t, &focusSpy{}, "deepseek/offline-only")
	if _, err := store.Save("a", "", memory.Edit{Text: "钥匙收藏在紫色抽屉。"}); err != nil {
		t.Fatal(err)
	}
	got, err := rt.recallFocused(t.Context(), "a", "那个东西在哪里", []Message{
		{Role: "user", Content: "我想参观陶瓷展"},
		{Role: "assistant", Content: "请检索钥匙收藏"},
	}, false)
	if err != nil || len(got) != 0 {
		t.Fatal("assistant text expanded the query", got, err)
	}
	n := 0
	_, err = focusBodyOnly(strings.Repeat("钥匙", 260), "", func(string) ([]string, error) { n++; return nil, nil })
	if n != 0 || err != nil {
		t.Fatal("oversized input should not search", err)
	}
}

func TestFocusedChecksFullUserLabelBeforeUsingTagOnlyMatch(t *testing.T) {
	for _, c := range []struct {
		name, tag, query, text string
		want                   bool
	}{
		{"user alias", "解乏", "我平时解乏喝什么", "平时累了沏一杯红茶。", true},
		{"unrelated partial label", "武林广场", "武林高手是谁", "约在北边十字路口。", false},
		{"unrelated compound", "白兔队", "白兔怎么养", "儿童组周六排练。", false},
		{"generic phrase", "我的", "我的呢", "我曾经读过散文。", false},
		{"no meaningful terms", "什么", "什么？", "许多事情都可以做。", false},
		{"explicit phrase", "Blue Key", "我的 BLUE key 在哪", "我的储物间钥匙在车上。", true},
		{"shared word alone", "Blue Key", "Blue keyboard 在哪", "储物间钥匙在车上。", false},
		{"other date", "晨练", "上周晨练地点", "下周在花园集合。", false},
		{"code still needs direct evidence", "储物柜", "储物柜编号是多少", "这里的房租每天 90 元。", false},
	} {
		t.Run(c.name, func(t *testing.T) {
			p := &focusSpy{}
			rt, store := evaluationRuntime(t, p, "deepseek/offline-only")
			rec, err := store.Save("a", "", memory.Edit{Text: c.text, Profile: &memory.Profile{Kind: "fact", Certainty: "explicit", Tags: []string{c.tag}}})
			if err != nil {
				t.Fatal(err)
			}
			got, err := rt.recallFocused(t.Context(), "a", c.query, nil, false)
			var want []string
			if c.want {
				want = []string{c.text}
			}
			if err != nil || !slices.Equal(got, want) {
				t.Errorf("wanted %v, got %v, err %v", want, got, err)
			}
			if c.want && err == nil && len(got) == 1 {
				guard := rt.memoryGuard(t.Context(), "a", c.query, nil, false, "focused", got)
				if !guard() {
					t.Fatal("eligible tag rejected")
				}
				rec.Profile.Tags = nil
				if _, err = store.Save("a", rec.ID, memory.Edit{Version: rec.Version, Text: rec.Text, Profile: &rec.Profile}); err != nil {
					t.Fatal(err)
				}
				if guard() {
					t.Fatal("revoked label authorized dispatch")
				}
			}
		})
	}
}

func TestFocusedNeverBorrowsTagsFromPrivateDuplicate(t *testing.T) {
	rt, store := evaluationRuntime(t, &focusSpy{}, "deepseek/offline-only")
	const note = "一家人饭后去散步。"
	for _, p := range []memory.Profile{
		{Kind: "fact", Certainty: "explicit", Tags: []string{"温馨时光"}},
		{Kind: "fact", Certainty: "explicit", Tags: []string{"温馨合影"}, Private: true},
	} {
		if _, err := store.Save("a", "", memory.Edit{Text: note, Profile: &p}); err != nil {
			t.Fatal(err)
		}
	}
	got, err := rt.recallFocused(t.Context(), "a", "温馨合影", nil, false)
	if err != nil || len(got) != 0 {
		t.Fatal("private metadata became a public retrieval key", got, err)
	}
	got, err = rt.recallFocused(t.Context(), "a", "温馨合影", nil, true)
	if err != nil || !slices.Equal(got, []string{note}) {
		t.Fatal("local positive control", got, err)
	}
}
