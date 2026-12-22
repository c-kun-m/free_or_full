package retrieval

import (
	"context"
	"encoding/binary"
	"errors"
	"math"
	"strings"
	"unicode/utf8"
)

const (
	MaxDimensions = 4096
	PairLimit     = 8
	MaxQueryRunes = 384
)

var (
	ErrUnavailable = errors.New("local retrieval model unavailable")
	ErrChanged     = errors.New("retrieval input changed")
	ErrVector      = errors.New("invalid local vector")
)

// Local implementations are installed by the operator. No method accepts a
// network destination, model choice or executable path from a paired client.
type Models struct {
	Vector   string `json:"vector_model,omitempty"`
	Reranker string `json:"reranker,omitempty"`
}

type Encoder interface {
	ModelsForIndex() Models
	Revision(context.Context) (string, error)
	// Recheck the revision and the caller's permission immediately before
	// forwarding the batch. Do not repeat it on error.
	Encode(context.Context, string, []string, func() bool) ([][]float64, error)
}

type PairScorer interface {
	ScorePairs(context.Context, string, string, []string, func() bool) ([]float64, error)
}

func ValidBatch(texts []string) bool {
	if len(texts) == 0 || len(texts) > MaxBatch {
		return false
	}
	size := 0
	for _, text := range texts {
		size += len(text)
		if len(text) > MaxInputBytes || size > MaxBatchBytes || strings.TrimSpace(text) == "" || !utf8.ValidString(text) || strings.IndexByte(text, 0) >= 0 {
			return false
		}
	}
	return true
}

func ValidQuery(text string) bool {
	return utf8.RuneCountInString(text) <= MaxQueryRunes && ValidBatch([]string{text})
}

// EncodeBatch accepts complete batches only. Validate each source and the
// dimensions again at the storage boundary, independent of the model adapter.
func EncodeBatch(ctx context.Context, p Encoder, rev string, texts []string, allowed func() bool) ([][]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if p == nil || rev == "" || !ValidBatch(texts) || allowed == nil {
		return nil, ErrVector
	}
	vectors, err := p.Encode(ctx, rev, texts, allowed)
	if err != nil {
		return nil, err
	}
	if len(vectors) != len(texts) {
		return nil, ErrVector
	}
	out := make([][]byte, len(texts))
	for i, v := range vectors {
		if len(v) != len(vectors[0]) {
			return nil, ErrVector
		}
		out[i], err = Pack(v)
		if err != nil {
			return nil, err
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

func Pack(v []float64) ([]byte, error) {
	if len(v) < 2 || len(v) > MaxDimensions {
		return nil, ErrVector
	}
	norm := 0.0
	for _, x := range v {
		norm += x * x
	}
	if !(norm > 1e-14) || math.IsInf(norm, 0) {
		return nil, ErrVector
	}
	b := make([]byte, len(v)*4)
	scale := 1 / math.Sqrt(norm)
	for i, x := range v {
		binary.LittleEndian.PutUint32(b[i*4:], math.Float32bits(float32(x*scale)))
	}
	return b, nil
}

// Check the persisted norm while scoring. A truncated or non-finite blob
// cannot silently compete with complete vectors from a different space.
func Similarity(a, b []byte) (float64, error) {
	if len(a) != len(b) || len(a) < 8 || len(a) > MaxDimensions*4 || len(a)%4 != 0 {
		return 0, ErrVector
	}
	var dot, na, nb float64
	for i := 0; i < len(a); i += 4 {
		x := float64(math.Float32frombits(binary.LittleEndian.Uint32(a[i:])))
		y := float64(math.Float32frombits(binary.LittleEndian.Uint32(b[i:])))
		dot += x * y
		na += x * x
		nb += y * y
	}
	if !(math.Abs(na-1) < .001 && math.Abs(nb-1) < .001) {
		return 0, ErrVector
	}
	return min(1, max(-1, dot/math.Sqrt(na*nb))), nil
}
