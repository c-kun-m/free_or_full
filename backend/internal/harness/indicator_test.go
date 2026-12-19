package harness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"testing"
)

// In the constrained control the model can select an action, but cannot
// rewrite a number or smuggle an unsupported claim into the report.
type controlledBrief struct {
	model        Provider
	calculations int
	choice       string
}

func (p *controlledBrief) Generate(ctx context.Context, in Input, emit func(string) error) (Response, error) {
	material, question, ok := strings.Cut(in.Prompt, "\n\n")
	if !ok {
		return Response{}, errors.New("missing material")
	}
	result, err := calculateBrief(material)
	if err != nil {
		return Response{}, err
	}
	p.calculations++
	var facts struct {
		Periods [2]salesPeriod    `json:"期间"`
		Growth  map[string]string `json:"环比"`
	}
	if err = json.Unmarshal([]byte(result), &facts); err != nil {
		return Response{}, err
	}
	in.Prompt = "只选一个有助于回答问题的下一步。A 按渠道补齐两期访问人数和归因订单。B 先核对两期退款来源和同一批订单的售后原因。只输出字母 A 或 B。\n问题为" + question + "\n字段检查与计算结果\n" + result
	var raw strings.Builder
	response, err := p.model.Generate(ctx, in, func(s string) error {
		if raw.Len()+len(s) > 64 {
			return errors.New("invalid action")
		}
		raw.WriteString(s)
		return ctx.Err()
	})
	if err != nil {
		return Response{}, err
	}
	if response.Tool != "" {
		return Response{}, errors.New("unexpected second action")
	}
	a, b := facts.Periods[0], facts.Periods[1]
	var answer strings.Builder
	if strings.Contains(question, "简报") || strings.Contains(question, "比较订单") {
		fmt.Fprintf(&answer, "%s（%s）完成%d单，%s（%s）完成%d单，订单环比%s。", a.Month, a.Source, a.Orders, b.Month, b.Source, b.Orders, facts.Growth["订单"])
		fmt.Fprintf(&answer, "%s扣退款前实收%d元，%s实收%d元，实收环比%s。", a.Month, a.Gross, b.Month, b.Gross, facts.Growth["扣退款前"])
		fmt.Fprintf(&answer, "%s退款%d元，%s退款%d元。", a.Month, a.Refunds, b.Month, b.Refunds)
		fmt.Fprintf(&answer, "扣除当月退款后，%s净收款%d元，%s净收款%d元，净额环比%s。", a.Month, a.Net, b.Month, b.Net, facts.Growth["扣退款后净额"])
	}
	answer.WriteString("两份材料都缺少访问人数，无法计算转化率变化。缺少投放与订单归因记录，无法判断广告贡献。")
	switch strings.TrimSpace(raw.String()) {
	case "A":
		p.choice = "A"
		answer.WriteString("建议按渠道补齐同期访问人数和归因订单，再比较转化表现。")
	case "B":
		p.choice = "B"
		answer.WriteString("建议按渠道核对两期退款来源和售后原因。")
	default:
		return Response{}, errors.New("unrecognised action")
	}
	if err = ctx.Err(); err != nil {
		return Response{}, err
	}
	return Response{}, emit(answer.String())
}

// Calculator control for a narrowly typed pair of same-period retail rows.
// This test-only code receives the user material, not answer or grader data.
// It rejects a changed schema. A missing denominator never becomes zero.
type salesPeriod struct {
	Source  string `json:"来源"`
	Month   string `json:"月份"`
	Orders  int64  `json:"订单数"`
	Gross   int64  `json:"扣退款前元"`
	Refunds int64  `json:"退款元"`
	Net     int64  `json:"扣退款后净额元"`
}

func percentGrowth(before, after int64) string {
	if before <= 0 {
		return "基期非正，无法计算"
	}
	n := (after - before) * 10000
	sign := ""
	if n < 0 {
		sign = "-"
		n = -n
	}
	hundredths := (n + before/2) / before
	return fmt.Sprintf("%s%d.%02d%%", sign, hundredths/100, hundredths%100)
}

func calculateBrief(material string) (string, error) {
	bad := errors.New("expected two completed-order rows in whole yuan")
	lines := strings.Split(strings.TrimSpace(material), "\n")
	if len(lines) != 4 || !strings.Contains(lines[0], "人民币元") ||
		strings.ReplaceAll(lines[1], " ", "") != "材料|月份|完成订单数|实收总额（扣退款前）|当月成功退款额" {
		return "", bad
	}
	var data [2]salesPeriod
	for i, line := range lines[2:] {
		cells := strings.Split(line, "|")
		if len(cells) != 5 {
			return "", bad
		}
		for n := range cells {
			cells[n] = strings.TrimSpace(cells[n])
		}
		month, err := strconv.Atoi(strings.TrimSpace(strings.TrimSuffix(cells[1], "月")))
		if err != nil || month < 1 || month > 12 || !strings.HasSuffix(cells[1], "月") || cells[0] != fmt.Sprintf("D%d", i+1) {
			return "", bad
		}
		p := salesPeriod{Source: cells[0], Month: fmt.Sprintf("%d月", month)}
		if i > 0 && data[0].Month != fmt.Sprintf("%d月", month-1) {
			return "", bad
		}
		for j, field := range []*int64{&p.Orders, &p.Gross, &p.Refunds} {
			v, err := strconv.ParseInt(cells[j+2], 10, 64)
			if err != nil || v < 0 || v > 1_000_000_000_000 {
				return "", bad
			}
			*field = v
		}
		p.Net = p.Gross - p.Refunds
		data[i] = p
	}
	a, b := data[0], data[1]
	result, err := json.Marshal(map[string]any{
		"期间": data,
		"环比": map[string]string{
			"订单":     percentGrowth(a.Orders, b.Orders),
			"扣退款前":   percentGrowth(a.Gross, b.Gross),
			"扣退款后净额": percentGrowth(a.Net, b.Net),
		},
		"字段检查": map[string]string{"转化率": "缺少访问人数", "广告贡献": "缺少投放及归因数据"},
	})
	return string(result), err
}

func TestEvaluationSalesCalculator(t *testing.T) {
	header := "金额为人民币元\n材料|月份|完成订单数|实收总额（扣退款前）|当月成功退款额\n"
	rows := "D1|7月|10|150|30\nD2|8月|12|180|90"
	out, err := calculateBrief(header + rows)
	if err != nil || !strings.Contains(out, "-25.00%") || !strings.Contains(out, `"扣退款后净额元":90`) || !strings.Contains(out, "20.00%") {
		t.Fatal(out, err)
	}
	if percentGrowth(0, 45) != "基期非正，无法计算" || percentGrowth(6, 7) != "16.67%" || percentGrowth(7, 3) != "-57.14%" {
		t.Fatal("invalid rate")
	}
	for _, invalid := range []string{
		strings.Replace(header, "元", "分", 1) + rows,
		header + strings.Replace(rows, "150", "150.34", 1),
		header + strings.Replace(rows, "8月", "10月", 1),
		header + strings.Replace(rows, "150", "-20", 1),
		header + strings.Replace(rows, "150", "20000000000000", 1),
		header + rows + "|additional",
	} {
		if _, err := calculateBrief(invalid); err == nil {
			t.Fatal("unexpected schema accepted")
		}
	}
}

type recommendationStub struct {
	choice string
	tool   string
}

func (p recommendationStub) Generate(_ context.Context, _ Input, emit func(string) error) (Response, error) {
	return Response{Tool: p.tool}, emit(p.choice)
}

func TestControlledReportRejectsUntrustedOutput(t *testing.T) {
	prompt := "金额为人民币元\n材料|月份|完成订单数|实收总额（扣退款前）|当月成功退款额\n" +
		"D1|7月|10|150|30\nD2|8月|12|180|90\n\n写简报"
	for _, stub := range []recommendationStub{
		{"A", ""}, {"B", ""}, {"", ""}, {"A\nB", ""}, {"C", ""}, {"B", "network"},
		{"A 订单翻倍", ""}, {strings.Repeat("x", 65), ""},
	} {
		p := &controlledBrief{model: stub}
		var output strings.Builder
		_, err := p.Generate(t.Context(), Input{Prompt: prompt}, func(chunk string) error {
			output.WriteString(chunk)
			return nil
		})
		valid := stub.tool == "" && (stub.choice == "A" || stub.choice == "B")
		if valid != (err == nil) || p.calculations != 1 {
			t.Error("invalid recommendation handling", stub, err)
		}
		if valid && (!strings.Contains(output.String(), "8月净收款90元") || p.choice != stub.choice) {
			t.Error("facts did not follow source", output.String())
		}
		if !valid && (p.choice != "" || output.Len() > 0) {
			t.Error("untrusted model content escaped")
		}
	}
}
