package research

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"phoneassistant/internal/retrieval"
)

const (
	libraryIndexLimit   = 1024
	perSearchBuildLimit = 128
	indexedTimeout      = 8 * time.Second
)

type semanticIndex struct {
	encoder retrieval.Encoder
	// RAM only. No file contents, titles or past questions are kept.
	vectors map[[32]byte][]byte
}

type IndexedResult struct {
	Hits   []Hit
	Notice string
	Check  func(context.Context) bool
}

// EnableIndex is set by the operator before the library is served.
// Plain Search remains lexical even on a capable host.
func (l *Library) EnableIndex(p retrieval.Encoder) {
	if p != nil {
		l.semantic = &semanticIndex{encoder: p}
	}
}
func (l *Library) HasIndex() bool { return l != nil && l.semantic != nil }

func libraryDigest(docs []document) [32]byte {
	h := sha256.New()
	for _, d := range docs {
		fmt.Fprintf(h, "%d:%s%d:", len(d.name), d.name, len(d.body))
		h.Write([]byte(d.body))
	}
	return [32]byte(h.Sum(nil))
}

// Use filename and nearest Markdown heading for local inference. Returned
// excerpts remain literal substrings and citations always use the real name.
func documentParts(d document) []retrieval.Passage {
	title := strings.TrimSuffix(d.name, filepath.Ext(d.name))
	var out []retrieval.Passage
	appendSection := func(header, body string) {
		for _, p := range retrieval.Split(d.name, body) {
			p.Part = len(out)
			p.Title = title
			if header != "" {
				p.Title += " · " + header
			}
			out = append(out, p)
		}
	}
	if !strings.EqualFold(filepath.Ext(d.name), ".md") {
		appendSection("", d.body)
		return out
	}
	head := ""
	start, offset := 0, 0
	fence := ""
	for line := range strings.SplitAfterSeq(d.body, "\n") {
		if len(out) > libraryIndexLimit {
			return out
		}
		s := strings.TrimSpace(line)
		if fence != "" {
			if strings.HasPrefix(s, fence) {
				fence = ""
			}
		} else if strings.HasPrefix(s, "```") || strings.HasPrefix(s, "~~~") {
			fence = s[:3]
		} else if strings.HasPrefix(s, "#") {
			body := strings.TrimLeft(s, "#")
			if len(s)-len(body) <= 6 && strings.HasPrefix(body, " ") && strings.TrimSpace(body) != "" {
				appendSection(head, d.body[start:offset])
				runes := []rune(strings.TrimSpace(body))
				head = string(runes[:min(80, len(runes))])
				start = offset
			}
		}
		offset += len(line)
	}
	appendSection(head, d.body[start:])
	return out
}

// Avoid an unbounded queue of workers if an approved file blocks in I/O.
func (l *Library) withIndex(ctx context.Context, wait time.Duration, fn func(context.Context) (IndexedResult, error)) (IndexedResult, error) {
	var empty IndexedResult
	ctx, cancel := context.WithTimeout(ctx, wait)
	defer cancel()
	select {
	case l.scanning <- struct{}{}:
	case <-ctx.Done():
		return empty, ctx.Err()
	}
	type response struct {
		r   IndexedResult
		err error
	}
	ch := make(chan response, 1)
	go func() {
		r, err := fn(ctx)
		<-l.scanning
		ch <- response{r, err}
	}()
	select {
	case <-ctx.Done():
		return empty, ctx.Err()
	case out := <-ch:
		if ctx.Err() != nil {
			return empty, ctx.Err()
		}
		return out.r, out.err
	}
}

func (l *Library) current(ctx context.Context, digest [32]byte) bool {
	if ctx.Err() != nil {
		return false
	}
	docs, err := l.documents(ctx)
	return err == nil && libraryDigest(docs) == digest && ctx.Err() == nil
}

func (l *Library) review(digest [32]byte) func(context.Context) bool {
	return func(parent context.Context) bool {
		_, err := l.withIndex(parent, timeout, func(ctx context.Context) (IndexedResult, error) {
			if !l.current(ctx, digest) {
				return IndexedResult{}, ErrUnavailable
			}
			return IndexedResult{}, nil
		})
		return err == nil
	}
}

func (l *Library) SearchIndexed(ctx context.Context, query string) (IndexedResult, error) {
	if !l.HasIndex() {
		return IndexedResult{}, ErrUnavailable
	}
	if !retrieval.ValidQuery(query) || !publicText(strings.ToLower(query)) {
		return IndexedResult{}, ErrQuery
	}
	return l.withIndex(ctx, indexedTimeout, func(ctx context.Context) (IndexedResult, error) {
		docs, err := l.documents(ctx)
		if err != nil {
			l.semantic.vectors = nil
			return IndexedResult{}, err
		}
		digest := libraryDigest(docs)
		allowed := func() bool { return l.current(ctx, digest) }
		result, err := l.semantic.search(ctx, query, docs, allowed)
		if err != nil {
			l.semantic.vectors = nil
			return IndexedResult{}, err
		}
		if !allowed() {
			l.semantic.vectors = nil
			return IndexedResult{}, ErrUnavailable
		}
		result.Check = l.review(digest)
		return result, nil
	})
}

func (index *semanticIndex) search(ctx context.Context, query string, docs []document, allowed func() bool) (IndexedResult, error) {
	fallback := func(reason string) (IndexedResult, error) {
		hits, err := basicSearch(ctx, query, docs)
		return IndexedResult{Hits: hits, Notice: reason + "，本次按关键词检索。"}, err
	}
	var passages []retrieval.Passage
	for _, doc := range docs {
		if err := ctx.Err(); err != nil {
			return IndexedResult{}, err
		}
		passages = append(passages, documentParts(doc)...)
		if len(passages) > libraryIndexLimit {
			index.vectors = nil
			return fallback("资料库超过混合检索的片段上限")
		}
	}
	if len(passages) == 0 {
		index.vectors = nil
		return IndexedResult{Hits: []Hit{}, Notice: "没有可用的资料。"}, nil
	}
	model := index.encoder.ModelsForIndex().Vector
	rev, err := index.encoder.Revision(ctx)
	if err != nil || rev == "" {
		index.vectors = nil
		return fallback("本机检索模型不可用")
	}
	keys := make([][32]byte, len(passages))
	current := make(map[[32]byte][]byte, len(passages))
	var pending []int
	for i, p := range passages {
		input := retrieval.DocumentInput(model, p)
		key := sha256.Sum256([]byte(model + "\x00" + rev + "\x00" + retrieval.Format + "\x00" + input))
		keys[i] = key
		if _, ok := current[key]; ok {
			continue
		}
		current[key] = index.vectors[key]
		if len(current[key]) == 0 {
			pending = append(pending, i)
		}
	}
	index.vectors = current
	budget := min(perSearchBuildLimit, len(pending))
	for start := 0; start < budget; start += retrieval.MaxBatch {
		batch := pending[start:min(start+retrieval.MaxBatch, budget)]
		texts := make([]string, len(batch))
		for j, i := range batch {
			texts[j] = retrieval.DocumentInput(model, passages[i])
		}
		data, err := retrieval.EncodeBatch(ctx, index.encoder, rev, texts, allowed)
		if err != nil {
			if errors.Is(err, retrieval.ErrChanged) || !allowed() {
				index.vectors = nil
				return IndexedResult{}, ErrUnavailable
			}
			return fallback("本机索引未完成")
		}
		for j, i := range batch {
			index.vectors[keys[i]] = data[j]
		}
	}
	if budget < len(pending) {
		return fallback(fmt.Sprintf("本机还需处理 %d 个不同的片段", len(pending)-budget))
	}
	for j, key := range keys {
		passages[j].Vector = index.vectors[key]
	}
	result, err := retrieval.Search(ctx, retrieval.Request{Query: query, Passages: passages, Model: index.encoder,
		Revision: rev, Allowed: allowed, Limit: maxHits, OnePerSource: true})
	if err != nil {
		return IndexedResult{}, err
	}
	out := IndexedResult{Hits: []Hit{}, Notice: "本次使用本地混合检索。"}
	if !result.Dense {
		out.Notice = "本机检索模型不可用，本次按关键词检索。"
	}
	for _, hit := range result.Hits {
		p := passages[hit.Index]
		out.Hits = append(out.Hits, Hit{Title: p.Source, Snippet: p.Text})
	}
	return out, nil
}
