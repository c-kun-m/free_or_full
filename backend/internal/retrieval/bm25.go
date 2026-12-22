package retrieval

import (
	"context"
	"math"
	"strings"
	"unicode"
	"unicode/utf8"
)

// The only term statistics needed by one request are the document
// frequencies of its own terms. Keep them local to the authorized snapshot.
// Reusing global IDF would leak information across paired devices.
const (
	k1         = 1.2
	lengthBias = .75
)

type queryTerm struct {
	word   string
	weight float64
	code   bool
	df     int
}

type occurrence struct {
	term      int
	frequency float64
}

type lexicalRow struct {
	length      int
	occurrences []occurrence
}

func wordChar(c rune) bool {
	return !unicode.Is(unicode.Han, c) && (unicode.IsLetter(c) || unicode.IsDigit(c))
}

// Preserve complete alphanumeric identifiers including internal punctuation.
// Index their components too, with a separate signal for an exact identifier.
func words(text string, emit func(string, float64, bool)) {
	s := strings.ToLower(text)
	var lastHan int = -1
	for i := 0; i < len(s); {
		c, size := utf8.DecodeRuneInString(s[i:])
		if unicode.Is(unicode.Han, c) {
			if lastHan >= 0 {
				emit(s[lastHan:i+size], 1, false)
			}
			if !strings.ContainsRune("的了呢啊呀吗是我你他她和在有么什哪几多怎个这那还就吗请", c) {
				emit(s[i:i+size], .18, false)
			}
			lastHan = i
			i += size
			continue
		}
		lastHan = -1
		if !wordChar(c) {
			i += size
			continue
		}
		start := i
		letters, digits := false, false
		for i < len(s) {
			r, n := utf8.DecodeRuneInString(s[i:])
			if wordChar(r) {
				letters = letters || unicode.IsLetter(r)
				digits = digits || unicode.IsDigit(r)
			} else if strings.ContainsRune("-._/", r) && i+n < len(s) {
				next, _ := utf8.DecodeRuneInString(s[i+n:])
				if !wordChar(next) {
					break
				}
			} else {
				break
			}
			i += n
		}
		word := s[start:i]
		if len(word) > 128 {
			continue
		}
		if digits && letters {
			emit(word, 3, true)
		} else {
			emit(word, 1, false)
		}
		if strings.ContainsAny(word, "-._/") {
			for _, part := range strings.FieldsFunc(word, func(c rune) bool { return strings.ContainsRune("-._/", c) }) {
				emit(part, .35, false)
			}
		}
	}
}

// BM25 over Chinese unigrams/bigrams and whole words. Local labels contribute
// to retrieval only. Heading/filename context has a slightly higher term
// frequency but cannot swamp a more relevant short passage by repetition.
func lexical(ctx context.Context, query string, passages []Passage, hits []Hit) error {
	indices := make(map[string]int)
	var terms []queryTerm
	codes := false
	words(query, func(w string, weight float64, code bool) {
		if i, found := indices[w]; found {
			terms[i].weight = max(weight, terms[i].weight)
			return
		}
		indices[w] = len(terms)
		terms = append(terms, queryTerm{word: w, weight: weight, code: code})
		codes = codes || code
	})
	if len(terms) == 0 {
		return ctx.Err()
	}
	rows := make([]lexicalRow, len(passages))
	counts := make([]float64, len(terms))
	used := make([]int, 0, len(terms))
	total := 0
	for i, p := range passages {
		if i%32 == 0 && ctx.Err() != nil {
			return ctx.Err()
		}
		row := &rows[i]
		multiplier := 1.0
		count := func(w string, _ float64, _ bool) {
			row.length++
			idx, ok := indices[w]
			if !ok {
				return
			}
			if counts[idx] == 0 {
				used = append(used, idx)
			}
			counts[idx] += multiplier
		}
		words(p.Text, count)
		multiplier = 1.5
		words(p.Title, count)
		words(p.Labels, count)
		for _, idx := range used {
			terms[idx].df++
			row.occurrences = append(row.occurrences, occurrence{idx, counts[idx]})
			counts[idx] = 0
		}
		used = used[:0]
		total += row.length
	}
	avg := float64(max(1, total)) / float64(max(1, len(rows)))
	var queryWeight float64
	for _, t := range terms {
		queryWeight += t.weight
	}
	for i, row := range rows {
		h := &hits[i]
		penalty := k1 * (1 - lengthBias + lengthBias*float64(row.length)/avg)
		for _, pair := range row.occurrences {
			t := terms[pair.term]
			idf := math.Log1p((float64(len(rows)-t.df) + .5) / (float64(t.df) + .5))
			h.BM25 += t.weight * idf * pair.frequency * (k1 + 1) / (pair.frequency + penalty)
			h.Coverage += t.weight / queryWeight
			h.CodeMatch = h.CodeMatch || t.code
			if t.weight >= 1 {
				h.Terms++
			}
		}
		h.CodeRequired = codes
	}
	return ctx.Err()
}
