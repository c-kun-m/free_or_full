package scheduler

import (
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/persona"
)

func TestMorningReportAndSuggestionsOnlyOnApproval(t *testing.T) {
	d, stop := openService(t, filepath.Join(t.TempDir(), "morning.sqlite"), nil)
	defer stop()
	c, err := d.Persona.Settings("a")
	must(t, err)
	c.Enabled = true
	c.Growth = true
	_, err = d.Persona.Save("a", c, d.now())
	must(t, err)
	p := policy(t, d)
	p.SuggestGoals = true
	p, err = d.Configure("a", p)
	must(t, err)
	request := Advance{Request: "press", Category: "research", Version: p.Version}
	if _, err = d.Advance("a", request); err == nil {
		t.Fatal("no evidence")
	}
	source, err := d.Memory.Enqueue("a", memory.Note{Category: "research", Request: "r1", Text: "我想了解便携咖啡机的功率"})
	must(t, err)
	report, err := d.Report("a")
	must(t, err)
	if report.Queue["research"] != 1 || report.Proposed != 0 || len(report.Runs) != 0 {
		t.Fatal(report)
	}
	run, err := d.Advance("a", request)
	must(t, err)
	again, err := d.Advance("a", request)
	must(t, err)
	if again.ID != run.ID {
		t.Fatal("reused request")
	}
	if ready(t, d).Status != "succeeded" {
		t.Fatal("failed")
	}
	plans, err := d.Goals.List("a")
	must(t, err)
	if len(plans) != 1 || plans[0].State != "proposed" || plans[0].Automatic || plans[0].Origin != source.ID {
		t.Fatal(plans)
	}
	src, err := d.Memory.Enqueue("a", memory.Note{Category: "reflection", Request: "r2", Text: "下次简短一点，不用太多文字"})
	must(t, err)
	request.Category = "reflection"
	if _, err = d.Advance("a", request); err != budget.Conflict {
		t.Fatal(err)
	}
	request.Request = "second"
	_, err = d.Advance("a", request)
	must(t, err)
	if ready(t, d).Status != "succeeded" {
		t.Fatal("reflection failed")
	}
	report, err = d.Report("a")
	must(t, err)
	if report.Changes != 1 || report.Proposed != 1 || len(report.Runs) != 2 || len(report.Days) != 7 || report.Pending != 2 ||
		report.Days[0].Total != 2 || report.Days[0].Reflection != 1 || report.Runs[0].Growth != 1 || report.Runs[1].Suggested != 1 {
		t.Fatal(report)
	}
	data, _ := json.Marshal(report)
	if strings.Contains(string(data), "功率") || strings.Contains(string(data), "简短") {
		t.Fatal("duplicated source in summary")
	}
	b, err := d.Report("b")
	must(t, err)
	if b.Days[0].Total != 0 || len(b.Runs) != 0 || b.Pending != 0 {
		t.Fatal(b)
	}
	must(t, d.Remove("a", src.ID, true))
	must(t, d.Remove("a", source.ID, true))
	report, err = d.Report("a")
	must(t, err)
	if report.Days[0].Total != 2 || report.Pending != 0 || report.Changes != 0 || report.Proposed != 0 || report.Runs[0].Draft != "" {
		t.Fatal(report)
	}
}

type viewModel struct{}

func (viewModel) Generate(_ context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	if !strings.Contains(in.Prompt, "反例：") {
		return harness.Response{}, emit("no opinion requested")
	}
	return harness.Response{}, emit("研究笔记\n观点：先验证延迟\n依据：没有实测数据\n反例：已有最新基准时可以直接对照")
}
func TestOpinionIsSeparateFromFactsAndRemovedWithEvidence(t *testing.T) {
	d, stop := openService(t, filepath.Join(t.TempDir(), "opinion.sqlite"), viewModel{})
	defer stop()
	c, err := d.Persona.Settings("a")
	must(t, err)
	c.Enabled = true
	c.Opinions = true
	_, err = d.Persona.Save("a", c, d.now())
	must(t, err)
	_, err = d.Configure("a", policy(t, d))
	must(t, err)
	enqueue(t, d, "research")
	other := enqueue(t, d, "research")
	must(t, d.Tick(night))
	if ready(t, d).Status != "succeeded" {
		t.Fatal("failed")
	}
	v, err := d.Persona.Get("a", d.now())
	must(t, err)
	if len(v.Events) != 1 || v.Events[0].Kind != "opinion" || v.Events[0].State != "pending" {
		t.Fatal(v)
	}
	facts, err := d.Memory.List("a", "")
	must(t, err)
	if len(facts) != 1 || facts[0].Text != "研究笔记" {
		t.Fatal(facts)
	}
	v, err = d.Persona.Change("a", persona.Command{Action: "accept", ID: v.Events[0].ID, Version: v.Settings.Version}, d.now())
	must(t, err)
	if v.Events[0].State != "accepted" {
		t.Fatal(v)
	}
	must(t, d.Remove("a", other.ID, true))
	v, err = d.Persona.Get("a", d.now())
	must(t, err)
	if len(v.Events) != 0 {
		t.Fatal("opinion remained without evidence")
	}
}
