package harness

import (
	"context"
	"strings"
	"testing"

	"phoneassistant/internal/memory"
)

func TestRetrievalTopicPreservesScope(t *testing.T) {
	for _, base := range []string{"我钥匙放哪儿了？", "我的报名号码是哪个?", "我昨天几点去的书店？"} {
		for _, style := range []string{"请简短回答。", "请用一句话告诉我！", "只要说结论就好。", "如果找不到证据就说「不确定」。", "\n请用中文回复，若无资料请说不知道。", "  不要猜测。"} {
			if got := retrievalTopic(base + style); got != base {
				t.Errorf("did not recognize %q", style)
			}
		}
		for _, tail := range []string{"请按明天的安排回答。", "请用北门的记录回答。", "只要 3 月以后的材料。", "上次我的答案是南门。", "还有柜子吗？", "记录中没有答案。", "不要回答旧地址。", "我说的是新家。", "答案发给阿杰", "发票号 K12", strings.Repeat("请", 513) + "回答。"} {
			prompt := base + tail
			if got := retrievalTopic(prompt); got != prompt {
				t.Errorf("lost qualification in %q", prompt)
			}
		}
	}
	for _, prompt := range []string{"？请简要回答。", "请用中文回答", "这周哪天休息？那下周呢？请简单回答。"} {
		if retrievalTopic(prompt) != prompt {
			t.Errorf("lost context in %q", prompt)
		}
	}
}

func TestRetrievalTopicUsesSameKeyForRecheck(t *testing.T) {
	rt, store, p, _ := crowded(t)
	for _, text := range []string{"晚间散步记录。", "冰球记录。", "学校值班记录。"} {
		if _, err := store.Save("a", "", memory.Edit{Text: text}); err != nil {
			t.Fatal(err)
		}
	}
	p.rank = func(_ context.Context, batch []string, valid func() bool) ([][]float64, error) {
		if !valid() || len(batch) != 7 || batch[0] != queryInstruction+"茶园在哪里？" || strings.Contains(strings.Join(batch, " "), "记录") {
			t.Fatal("formatting changed retrieval or disclosed unrelated notes", batch)
		}
		return rankNotes(batch), nil
	}
	query := "茶园在哪里？若没有记录，请说不清楚。"
	out, route, err := rt.recallHybrid(t.Context(), "a", query, nil)
	if err != nil || route != "reranked" || len(out) == 0 || p.calls.Load() != 1 {
		t.Fatal(route, err, out)
	}
	if !rt.memoryGuard(t.Context(), "a", query, nil, true, route, out)() {
		t.Fatal("eligibility check used a different topic")
	}
	for _, q := range []string{"没有任何匹配的关键词？若没有记录，请说不清楚。", "春雨？记录里没找到就说未知。"} {
		out, route, err = rt.recallHybrid(t.Context(), "a", q, nil)
		if err != nil || route != "lexical" || len(out) != 0 || p.calls.Load() != 1 {
			t.Fatal("style matched unrelated notes", route, out, err)
		}
	}
}
