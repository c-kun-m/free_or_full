//go:build evalmodel

package harness

import (
	"slices"
	"testing"
)

func TestScopeEvaluationBoundaries(t *testing.T) {
	input := []string{"花城饭店给我朋友订在天字间。", "花城酒店给我订在地字间。", "花城饭店明天给我订在玄字间。", "我在花城饭店的位子是黄字间。", "花城饭店在北区。"}
	got := EvaluationWindow("我今天在花城饭店订的哪个包间？", input, true)
	if !slices.Equal(got, input[3:]) {
		t.Error(got)
	}
	if !slices.Equal(EvaluationWindow("我今天在花城饭店订的哪个包间？", input, false), input[:2]) {
		t.Error("time-only control")
	}
	if trialRole("我和姐姐出门") != "" || trialRole("哥哥和弟弟一起") != "" || trialRole("我妹") != "妹妹" || trialRole("我朋友") != "朋友" {
		t.Error("ambiguous role")
	}
	if trialAnchor("什么时候到家？", []string{"什么时候回家还不知道。", "什么时候回家看天气。"}) != "" {
		t.Error("question prefix mistaken for an entity")
	}
	if trialAnchor("橡树屋的活动几点开始？", []string{"橡树屋今天不开。", "相约橡树屋。"}) != "" {
		t.Error("insufficient prefix support")
	}
}
