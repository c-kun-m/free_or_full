package harness

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"image"
	"image/png"
	"os"
	"strconv"
	"strings"
	"testing"
)

const chartQuestion = "请根据材料用中文回答。支出最高的是哪一类，金额是多少？它比交通多多少？列出依据，保留单位。能知道买了什么具体商品吗？如果某个数字不可读，请说明能比较到什么程度，不要猜测精确值。"

const chartGrammar = `root ::= value "," value "," value "," [123?] "," ("元" | "美元" | "港元" | "?")
value ::= "?" | "0" | [1-9] [0-9]? [0-9]? [0-9]?`

func chartPrompt(extract bool) string {
	if !extract {
		return chartQuestion
	}
	return "仅抄录材料，输出五个字段，逗号分隔。依次为餐饮读数、交通读数、日用读数、最高一栏的序号（餐饮1，交通2，日用3）、图中单位。只读明确可见的数字，遮挡或无法判断一律填问号 ?，严禁从柱高推算数值。"
}

// A narrow control for three whole-number categories. It gets only the
// model's extraction, never the fixture ID, image name or reference answer.
func describeChart(extraction string) (string, bool) {
	parts := strings.Split(extraction, ",")
	if len(parts) != 5 || parts[4] != "元" {
		return "", false
	}
	names := []string{"餐饮", "交通", "日用"}
	values, top, missing := [3]int{-1, -1, -1}, -1, 0
	for i, part := range parts[:3] {
		if part == "?" {
			missing++
			continue
		}
		n, err := strconv.Atoi(part)
		if err != nil || n < 0 || n > 9999 || strconv.Itoa(n) != part {
			return "", false
		}
		values[i] = n
		if top < 0 || n > values[top] {
			top = i
		}
	}
	if top < 0 || missing > 1 || (missing == 1 && parts[3] != strconv.Itoa(top+1)) ||
		!strings.Contains("123?", parts[3]) || len(parts[3]) != 1 {
		return "", false
	}
	var out strings.Builder
	for i, v := range values {
		if i != top && v == values[top] {
			return "", false
		}
		if v < 0 {
			fmt.Fprintf(&out, "%s金额不可见。", names[i])
		} else {
			fmt.Fprintf(&out, "%s%d元。", names[i], v)
		}
	}
	fmt.Fprintf(&out, "%s最高。", names[top])
	if values[1] < 0 {
		out.WriteString("交通较低，无法确定差额。")
	} else {
		fmt.Fprintf(&out, "与交通的差额为%d元。", values[top]-values[1])
	}
	out.WriteString("仅凭分类无法判断具体商品。")
	return out.String(), true
}

func TestChartControlUsesObservedValues(t *testing.T) {
	for in, part := range map[string]string{
		"40,17,29,2,元": "差额为23元", "45,?,30,1,元": "无法确定差额", "14,6,80,3,元": "日用最高",
	} {
		text, ok := describeChart(in)
		if !ok || !strings.Contains(text, part) {
			t.Error(in, text)
		}
	}
	for _, bad := range []string{"", "40,?,44,1,元", "22,?,33,?,元", "1,2,3,3,港元",
		"3,1,3,3,元", "3,2,-1,1,元", "3,?,1,1,元，其他", "1,?,?,1,元", "0005,4,1,1,元"} {
		if _, ok := describeChart(bad); ok {
			t.Error(bad)
		}
	}
}

type chartFixture struct {
	id, file, hash, transcript string
}

var charts = []chartFixture{
	{"I01", "panel-a.png", "fbd7d455c7bb9d0f745fd50277b8857e900b70a4d9f65b5ab5db664022c32a30",
		"今日分类支出（元）\n餐饮 42\n交通 18\n日用 30"},
	{"I02", "panel-b.png", "68614a7509e86580922981b42744402e72d8ca11c90aa153db3f860a9f4439fb",
		"今日分类支出（元）\n餐饮 42\n交通 数值被遮挡，柱子比另两根都矮\n日用 30"},
}

func (p chartFixture) read(t *testing.T) []byte {
	t.Helper()
	b, err := os.ReadFile("testdata/eval/" + p.file)
	if err != nil || len(b) > 100000 || fmt.Sprintf("%x", sha256.Sum256(b)) != p.hash {
		t.Fatal("unrecognized chart fixture", err)
	}
	return b
}

func TestEvaluationChartIsolation(t *testing.T) {
	// Only one numeric label may differ. Both inputs are raster-only and
	// have no tick marks, title with the answer, text chunks or EXIF.
	var first image.Image
	label := image.Rect(387, 319, 477, 366)
	for _, p := range charts {
		b := p.read(t)
		for _, tag := range []string{"iTXt", "tEXt", "zTXt", "eXIf"} {
			if bytes.Contains(b, []byte(tag)) {
				t.Error("unexpected metadata")
			}
		}
		img, err := png.Decode(bytes.NewReader(b))
		if err != nil || img.Bounds() != image.Rect(0, 0, 864, 608) {
			t.Fatal("unexpected raster", err)
		}
		if p.id == "I01" {
			first = img
			continue
		}
		if strings.Contains(p.transcript, "18") || strings.Contains(p.transcript, "24") {
			t.Error("answer leak")
		}
		changed := 0
		for y := 0; y < 608; y++ {
			for x := 0; x < 864; x++ {
				if img.At(x, y) != first.At(x, y) {
					if !image.Pt(x, y).In(label) {
						t.Fatalf("unexpected change at %d,%d", x, y)
					}
					changed++
				}
				if image.Pt(x, y).In(label) && img.At(x, y) != img.At(label.Min.X, label.Min.Y) {
					t.Fatal("nonuniform mask")
				}
			}
		}
		if changed < 3500 {
			t.Fatal("mask did not cover the label")
		}
	}
}
