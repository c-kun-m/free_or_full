package research

import (
	"math/bits"
	"path/filepath"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Each distinct query term has one bit, keeping rank memory and repetition
// effects bounded even for long, keyword-stuffed documents.
type terms struct {
	words     map[string]uint64
	singleHan bool
}

func keywords(q string) terms {
	q = strings.TrimSpace(q)
	r, n := utf8.DecodeRuneInString(q)
	out := terms{words: make(map[string]uint64), singleHan: n == len(q) && unicode.Is(unicode.Han, r)}
	out.tokenize(strings.ToLower(q), func(word string, _ int) {
		if len(out.words) >= 48 || len(word) > 96 || out.words[word] != 0 {
			return
		}
		switch word {
		case "the", "that", "this", "and", "are", "for", "from", "can", "how", "what", "with", "where", "which", "please",
			"什么", "怎么", "如何", "请问", "是否", "可以", "哪些", "这个", "那个", "我们", "你们", "为什":
			return
		}
		out.words[word] = uint64(1) << len(out.words)
	})
	return out
}

// Emit whole words and overlapping Han bigrams. Offsets count runes rather
// than bytes to avoid truncating a UTF-8 sequence in a displayed excerpt.
func (t terms) tokenize(text string, emit func(string, int)) {
	start, prev, pos := -1, -1, 0
	for i, r := range text {
		if r >= utf8.RuneSelf && unicode.Is(unicode.Han, r) {
			if start >= 0 {
				emit(text[start:i], pos-1)
				start = -1
			}
			if t.singleHan {
				emit(text[i:i+utf8.RuneLen(r)], pos)
			} else if prev >= 0 {
				emit(text[prev:i+utf8.RuneLen(r)], pos)
			}
			prev = i
		} else {
			prev = -1
			if unicode.IsLetter(r) || unicode.IsNumber(r) {
				if start < 0 {
					start = i
				}
			} else if start >= 0 {
				emit(text[start:i], pos-1)
				start = -1
			}
		}
		pos++
	}
	if start >= 0 {
		emit(text[start:], pos-1)
	}
}

// Score distinct overlap across the title and body, favoring passages with
// nearby matches. Adjacent half-windows cover terms crossing a boundary.
func rank(query terms, name, body string) (int, string) {
	lower := strings.ToLower(body)
	if !publicText(lower) {
		return 0, ""
	}
	var title, all, prev, current uint64
	query.tokenize(strings.ToLower(strings.TrimSuffix(name, filepath.Ext(name))), func(word string, _ int) { title |= query.words[word] })
	const step = maxSnippet / 2
	best, start, bucket := 0, 0, 0
	query.tokenize(lower, func(word string, pos int) {
		mask := query.words[word]
		if mask == 0 {
			return
		}
		next := pos / step
		if next != bucket {
			prev = current
			if next > bucket+1 {
				prev = 0
			}
			current = 0
			bucket = next
		}
		current |= mask
		all |= mask
		if score := bits.OnesCount64(current | prev); score > best {
			best = score
			// Leave a little room ahead of the first hit in each passage.
			start = max(0, pos-step)
			if prev != 0 {
				start = (bucket - 1) * step
			}
		}
	})
	score := 4*bits.OnesCount64(title) + bits.OnesCount64(all) + 2*best
	if score == 0 {
		return 0, ""
	}
	start = min(start, max(0, utf8.RuneCountInString(body)-maxSnippet))
	// Slice just the returned passage without allocating a full rune array.
	left, right, pos := 0, len(body), 0
	for offset := range body {
		if pos == start {
			left = offset
		}
		if pos == start+maxSnippet {
			right = offset
			break
		}
		pos++
	}
	excerpt := body[left:right]
	fields := strings.Fields(excerpt)
	if len(fields) == 0 {
		return 0, ""
	}
	if len(fields) == 1 {
		return score, strings.Clone(fields[0])
	}
	return score, strings.Join(fields, " ")
}
