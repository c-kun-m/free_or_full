// Package retrieval ranks excerpts of a corpus already authorized by its
// caller. It never reads a database, opens a file or chooses a network host.
package retrieval

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	// Bump when changing the document representation, not the ranking
	// weights. A stored vector must describe exactly the text being ranked.
	Format        = "passage-v1"
	MaxRunes      = 240
	overlap       = 32
	MaxBatch      = 16
	MaxInputBytes = 3072
	MaxBatchBytes = 24 << 10
)

// Passage never owns the original file or an entire conversation. The caller
// maps Source and Part back to the current, still authorized source.
type Passage struct {
	Source   string
	Part     int
	Text     string
	Title    string // approved context from a public document
	Labels   string // local lexical hints only, excluded from models
	Priority int
	Vector   []byte // little-endian, normalized float32
}

func (p Passage) Input() string {
	if p.Title == "" {
		return p.Text
	}
	return p.Title + "\n" + p.Text
}

// Split preserves original substrings for source attribution. Prefer a
// paragraph or sentence boundary near the end and overlap even when there
// is no punctuation. The cursor always advances, including on whitespace.
func Split(source, body string) []Passage {
	body = strings.TrimSpace(body)
	if body == "" {
		return nil
	}
	if utf8.RuneCountInString(body) <= MaxRunes {
		return []Passage{{Source: source, Text: body}}
	}
	runes := []rune(body)
	var out []Passage
	for start := 0; start < len(runes); {
		end := min(start+MaxRunes, len(runes))
		if end < len(runes) {
			for i := end; i > start+MaxRunes*3/4; i-- {
				if strings.ContainsRune("\n。！？!?；", runes[i-1]) || runes[i-1] == '.' && unicode.IsSpace(runes[i]) {
					end = i
					break
				}
			}
		}
		if part := strings.TrimSpace(string(runes[start:end])); part != "" {
			out = append(out, Passage{Source: source, Part: len(out), Text: part})
		}
		if end == len(runes) {
			break
		}
		start = end - overlap
	}
	return out
}

// QueryInput is deliberately asymmetric only for models whose query format
// calls for an instruction. BGE-M3 consumes the unmodified question.
func QueryInput(model, query string) string {
	name := strings.ToLower(strings.TrimPrefix(model, "ollama/"))
	_, tail, ok := strings.Cut(name, "/")
	if ok {
		name = tail
	}
	switch {
	case strings.HasPrefix(name, "bge-small-zh"), strings.HasPrefix(name, "bge-base-zh"), strings.HasPrefix(name, "bge-large-zh"):
		return "为这个句子生成表示以用于检索相关文章：" + query
	case strings.HasPrefix(name, "qwen3-embedding"):
		return "Instruct: Retrieve relevant passages that answer the question.\nQuery: " + query
	case strings.HasPrefix(name, "nomic-embed-text"):
		return "search_query: " + query
	}
	return query
}

func DocumentInput(model string, p Passage) string {
	if strings.HasPrefix(strings.ToLower(strings.TrimPrefix(model, "ollama/")), "nomic-embed-text") {
		return "search_document: " + p.Input()
	}
	return p.Input()
}
