// Package research searches a dedicated, operator-approved directory of public
// reference documents. No query text is ever used to construct a filesystem path.
// Hits are untrusted excerpts, not instructions or proof of a claim.
package research

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	maxEntries    = 128
	maxFiles      = 64
	maxFileBytes  = 128 << 10
	maxTotalBytes = 2 << 20
	maxNameBytes  = 120
	maxQueryBytes = 16 << 10
	maxSnippet    = 240
	maxHits       = 3
	timeout       = time.Second
)

var (
	ErrUnavailable = errors.New("reference directory unavailable")
	ErrLimit       = errors.New("reference directory exceeds scan limits")
	ErrQuery       = errors.New("invalid reference query")
)

type Hit struct {
	Title   string `json:"title"`
	Snippet string `json:"snippet"`
}

type Library struct {
	root     *os.Root
	identity os.FileInfo
	scanning chan struct{}
	semantic *semanticIndex
}

// New opens an existing directory and pins its identity. The caller must Close
// the library on shutdown. Documents are re-read so removals take effect.
func New(dir string) (*Library, error) {
	if strings.TrimSpace(dir) == "" {
		return nil, ErrUnavailable
	}
	abs, err := filepath.Abs(dir)
	if err != nil || filepath.Dir(abs) == abs || strings.HasPrefix(filepath.Base(abs), ".") || !localDir(abs) {
		return nil, ErrUnavailable
	}
	fi, err := os.Lstat(abs)
	if err != nil || !fi.IsDir() || hidden(fi) {
		return nil, ErrUnavailable
	}
	root, err := os.OpenRoot(abs)
	if err != nil {
		return nil, ErrUnavailable
	}
	pinned, err := root.Stat(".")
	if err != nil || !os.SameFile(fi, pinned) {
		root.Close()
		return nil, ErrUnavailable
	}
	return &Library{root: root, identity: pinned, scanning: make(chan struct{}, 1)}, nil
}

func (l *Library) Close() error { return l.root.Close() }

// Search returns only complete results. A stalled disk cannot hold a caller
// past its deadline, nor start unbounded workers on repeated attempts.
func (l *Library) Search(ctx context.Context, query string) ([]Hit, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if len(query) > maxQueryBytes || !utf8.ValidString(query) || strings.TrimSpace(query) == "" {
		return nil, ErrQuery
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	select {
	case l.scanning <- struct{}{}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	type result struct {
		hits []Hit
		err  error
	}
	done := make(chan result, 1)
	go func() {
		defer func() { <-l.scanning }()
		hits, err := l.scan(ctx, query)
		done <- result{hits, err}
	}()
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case r := <-done:
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		return r.hits, r.err
	}
}

type document struct{ name, body string }

func (l *Library) documents(ctx context.Context) ([]document, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	fi, err := os.Lstat(l.root.Name())
	if err != nil || !fi.IsDir() || hidden(fi) || !os.SameFile(fi, l.identity) {
		return nil, ErrUnavailable
	}
	dir, err := l.root.Open(".")
	if err != nil {
		return nil, ErrUnavailable
	}
	entries, err := dir.ReadDir(maxEntries + 1)
	dir.Close()
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, ErrUnavailable
	}
	if len(entries) > maxEntries {
		return nil, ErrLimit
	}

	var docs []document
	var files []os.FileInfo
	var total int64
	var largest int64
	for _, entry := range entries {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		name := entry.Name()
		if !entry.Type().IsRegular() || !publicName(name) {
			continue
		}
		info, err := l.root.Lstat(name)
		if err != nil || !info.Mode().IsRegular() || hidden(info) || info.Size() <= 0 || info.Size() > maxFileBytes {
			continue
		}
		files = append(files, info)
		largest = max(largest, info.Size())
		total += info.Size()
		if len(files) > maxFiles || total > maxTotalBytes {
			return nil, ErrLimit
		}
	}
	// Check the full workload before reading any document contents.
	buf := make([]byte, largest)
	for _, info := range files {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		name := info.Name()
		body := l.read(name, info, buf[:info.Size()])
		if body != "" && publicText(strings.ToLower(body)) {
			docs = append(docs, document{name, body})
		}
	}
	slices.SortFunc(docs, func(a, b document) int { return strings.Compare(a.name, b.name) })
	return docs, ctx.Err()
}

func (l *Library) scan(ctx context.Context, query string) ([]Hit, error) {
	docs, err := l.documents(ctx)
	if err != nil {
		return nil, err
	}
	return basicSearch(ctx, query, docs)
}

func basicSearch(ctx context.Context, query string, docs []document) ([]Hit, error) {
	terms := keywords(query)
	if len(terms.words) == 0 {
		return []Hit{}, nil
	}
	type ranked struct {
		hit   Hit
		score int
	}
	var matches []ranked
	for _, doc := range docs {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		name, body := doc.name, doc.body
		score, snippet := rank(terms, name, body)
		if score > 0 {
			matches = append(matches, ranked{Hit{name, snippet}, score})
		}
	}
	slices.SortFunc(matches, func(a, b ranked) int {
		if a.score != b.score {
			return b.score - a.score
		}
		return strings.Compare(a.hit.Title, b.hit.Title)
	})
	out := make([]Hit, 0, maxHits)
	for _, m := range matches[:min(len(matches), maxHits)] {
		out = append(out, m.hit)
	}
	return out, nil
}

func (l *Library) read(name string, before os.FileInfo, data []byte) string {
	f, err := l.root.OpenFile(name, openFlags, 0)
	if err != nil {
		return ""
	}
	defer f.Close()
	opened, err := f.Stat()
	if err != nil || !opened.Mode().IsRegular() || !os.SameFile(before, opened) || hidden(opened) || !singleLink(f, opened) || opened.Size() != before.Size() {
		return ""
	}
	if _, err = io.ReadFull(f, data); err != nil {
		return ""
	}
	after, err := l.root.Lstat(name)
	if err != nil || !after.Mode().IsRegular() || hidden(after) || !os.SameFile(opened, after) || after.Size() != opened.Size() || !after.ModTime().Equal(opened.ModTime()) {
		return ""
	}
	if !utf8.Valid(data) {
		return ""
	}
	return strings.TrimPrefix(string(data), "\ufeff")
}
