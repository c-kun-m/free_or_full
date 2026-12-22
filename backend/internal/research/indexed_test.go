package research

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"phoneassistant/internal/retrieval"
)

type publicEncoder struct {
	inputs        [][]string
	revision      string
	offline       bool
	before, after func()
}

func (p *publicEncoder) ModelsForIndex() retrieval.Models {
	return retrieval.Models{Vector: "local/test"}
}
func (p *publicEncoder) Revision(ctx context.Context) (string, error) { return p.revision, ctx.Err() }
func (p *publicEncoder) Encode(ctx context.Context, rev string, input []string, allowed func() bool) ([][]float64, error) {
	if p.offline || rev != p.revision {
		return nil, retrieval.ErrUnavailable
	}
	if p.before != nil {
		p.before()
	}
	if !allowed() {
		return nil, retrieval.ErrChanged
	}
	p.inputs = append(p.inputs, slices.Clone(input))
	out := make([][]float64, len(input))
	for i, s := range input {
		if strings.Contains(s, "赤壁") || strings.Contains(s, "古代水上战役") {
			out[i] = []float64{1, 0}
		} else {
			out[i] = []float64{0, 1}
		}
	}
	if p.after != nil {
		p.after()
	}
	return out, ctx.Err()
}

func TestIndexedDocumentsStaySeparateAndRevalidate(t *testing.T) {
	dir := t.TempDir()
	put(t, dir, "航海.md", "# 江上旧事\n赤壁之战发生在公元208年。\n## 风向\n船员依据天气调整船帆。")
	put(t, dir, "杂记.txt", "晚间城市灯光很明亮。")
	put(t, dir, "隐藏.md", "有用内容\n"+strings.Repeat("安全", 500)+"\npassword = do-not-embed")
	put(t, dir, ".file.txt", "不应被索引")
	put(t, dir, "账单.md", "不应读取")
	l := library(t, dir)
	engine := &publicEncoder{revision: "v1"}
	if _, err := l.SearchIndexed(t.Context(), "古代水上战役"); !errors.Is(err, ErrUnavailable) {
		t.Fatal(err)
	}
	l.EnableIndex(engine)
	if hits := lookup(t, l, "古代水上战役"); len(hits) != 0 || len(engine.inputs) != 0 {
		t.Fatal("legacy path changed", hits)
	}
	for _, q := range []string{"", "我的密码", "含有 API_KEY 标记", strings.Repeat("问", 385)} {
		if _, err := l.SearchIndexed(t.Context(), q); !errors.Is(err, ErrQuery) {
			t.Fatal("invalid query accepted", err)
		}
	}
	q := "古代水上战役"
	first, err := l.SearchIndexed(t.Context(), q)
	if err != nil || len(first.Hits) != 1 || first.Hits[0].Title != "航海.md" || !strings.Contains(first.Hits[0].Snippet, "208年") || !first.Check(t.Context()) {
		t.Fatal("dense-only hit", first.Hits, err)
	}
	if len(engine.inputs) != 2 || len(engine.inputs[0]) != 3 || !slices.Equal(engine.inputs[1], []string{q}) {
		t.Fatal("wrong inputs", engine.inputs)
	}
	raw := strings.Join(engine.inputs[0], "\n")
	if strings.Contains(raw, "不应") || strings.Contains(raw, "隐藏") || strings.Contains(raw, "password") || strings.Contains(raw, dir) || !strings.Contains(raw, "航海 · 江上旧事") || !strings.Contains(raw, "航海 · 风向") {
		t.Fatal("wrong context", raw)
	}
	if _, err = l.SearchIndexed(t.Context(), q); err != nil || len(engine.inputs) != 3 {
		t.Fatal("duplicate document calls", err)
	}
	put(t, dir, "杂记.txt", "新加入的天气记录。")
	if first.Check(t.Context()) {
		t.Fatal("accepted an old source snapshot")
	}
	if _, err = l.SearchIndexed(t.Context(), q); err != nil || len(engine.inputs) != 5 || len(engine.inputs[3]) != 1 || !strings.Contains(engine.inputs[3][0], "天气记录") {
		t.Fatal("expected only one changed input")
	}
	engine.revision = "v2"
	if _, err = l.SearchIndexed(t.Context(), q); err != nil || len(engine.inputs[5]) != 3 {
		t.Fatal("model space mixed")
	}
	if err = os.Remove(filepath.Join(dir, "航海.md")); err != nil {
		t.Fatal(err)
	}
	last, err := l.SearchIndexed(t.Context(), q)
	if err != nil || len(last.Hits) != 0 || len(l.semantic.vectors) != 1 {
		t.Fatal("retained removed file", last.Hits, err)
	}
	engine.offline = true
	result, err := l.SearchIndexed(t.Context(), "天气记录")
	if err != nil || len(result.Hits) != 1 || !strings.Contains(result.Notice, "关键词") {
		t.Fatal("fallback failed", result, err)
	}
}

func TestIndexedLibraryGuardsBothDispatchAndResponse(t *testing.T) {
	for _, stage := range []string{"before", "after"} {
		t.Run(stage, func(t *testing.T) {
			dir := t.TempDir()
			put(t, dir, "日记.txt", "赤壁之战。")
			engine := &publicEncoder{revision: "one"}
			l := library(t, dir)
			l.EnableIndex(engine)
			var replaceErr error
			replace := func() { replaceErr = os.WriteFile(filepath.Join(dir, "日记.txt"), []byte("password = new"), 0600) }
			if stage == "before" {
				engine.before = replace
			} else {
				engine.after = replace
			}
			hits, err := l.SearchIndexed(t.Context(), "古代水上战役")
			if err == nil || len(hits.Hits) > 0 || replaceErr != nil || stage == "before" && len(engine.inputs) != 0 || len(l.semantic.vectors) != 0 {
				t.Fatal("stale result", err, replaceErr, engine.inputs)
			}
		})
	}
}

func TestIndexedLibraryBudgetAndMarkdown(t *testing.T) {
	dir := t.TempDir()
	var chapters strings.Builder
	for i := range perSearchBuildLimit + 2 {
		fmt.Fprintf(&chapters, "## 章节%d\n这里写着第%d段赤壁史料。\n", i, i)
	}
	put(t, dir, "选集.md", chapters.String())
	l := library(t, dir)
	p := &publicEncoder{revision: "v1"}
	l.EnableIndex(p)
	res, err := l.SearchIndexed(t.Context(), "赤壁")
	if err != nil || !strings.Contains(res.Notice, "还需处理 2") || len(p.inputs) != perSearchBuildLimit/retrieval.MaxBatch {
		t.Fatal("unbounded build", res, err, len(p.inputs))
	}
	res, err = l.SearchIndexed(t.Context(), "古代水上战役")
	if err != nil || !strings.Contains(res.Notice, "混合") || len(p.inputs) != perSearchBuildLimit/retrieval.MaxBatch+2 || len(res.Hits) != 1 {
		t.Fatal(res, err, p.inputs)
	}
	parts := documentParts(document{name: "Notes.md", body: "# Summary\nxxx\n~~~\n# quoted\n~~~\n## More\nfine"})
	if len(parts) != 2 || !strings.Contains(parts[0].Title, "Summary") || !strings.Contains(parts[1].Title, "More") {
		t.Fatal(parts)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err = l.SearchIndexed(ctx, "古代水上战役"); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}
