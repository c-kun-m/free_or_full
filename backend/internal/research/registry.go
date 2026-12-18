package research

import (
	"context"
	"errors"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"phoneassistant/internal/goals"
	"phoneassistant/internal/memory"
)

var (
	ErrDenied     = errors.New("tool not authorized")
	ErrPrivate    = errors.New("question not suitable for external tools")
	ErrNoEvidence = errors.New("no evidence found")
	ErrBadReport  = errors.New("unusable tool result")
	personal      = regexp.MustCompile("(?i)(?:[[:alnum:]_.+-]+@[[:alnum:]_.-]+[.][a-z]{2,}|(?:[+0-9][ -]?){7,}|(?:[0-9]{1,3}[.]){3}[0-9]{1,3}|BEGIN [A-Z ]*PRIVATE KEY|[/\\\\]Users[/\\\\]|/home/|(?:token|password|sec(?:ret)?|key|code)=|身份证|银行卡|家庭住址|验证码|支付密码|手机号|收件地址)")
)

type Spec struct {
	ID       string `json:"id"`
	Target   string `json:"target"`
	Seconds  int    `json:"timeout_seconds"`
	MaxRunes int    `json:"max_runes"`
	Network  bool   `json:"network"`
}
type Report struct {
	Text    string
	Sources []goals.Reference
}
type Tool interface {
	Describe() Spec
	Execute(context.Context, string) (Report, error)
}

// Registration is confined to host startup. A goal supplies a question, never
// a command line, server address, file path, model, timeout or another tool.
type Registry struct{ tools map[string]Tool }

func Register(tools ...Tool) (*Registry, error) {
	reg := &Registry{tools: make(map[string]Tool)}
	for _, t := range tools {
		if t == nil {
			return nil, ErrDenied
		}
		s := t.Describe()
		if (s.ID != goals.Web && s.ID != goals.Codex) || !strings.HasPrefix(s.Target, s.ID+"/") ||
			s.Target == s.ID+"/" || !s.Network || s.Seconds < 1 || s.Seconds > 300 || s.MaxRunes < 1 ||
			s.MaxRunes > 240 || reg.tools[s.ID] != nil {
			return nil, ErrDenied
		}
		reg.tools[s.ID] = t
	}
	return reg, nil
}

func (r *Registry) Specs() []Spec {
	out := []Spec{}
	if r != nil {
		for _, tool := range r.tools {
			out = append(out, tool.Describe())
		}
		slices.SortFunc(out, func(a, b Spec) int { return strings.Compare(a.ID, b.ID) })
	}
	return out
}

func (r *Registry) Validate(id, target, q string) error {
	if r == nil || r.tools[id] == nil {
		return ErrDenied
	}
	s := r.tools[id].Describe()
	if s.ID != id || s.Target != target {
		return ErrDenied
	}
	if !utf8.ValidString(q) || strings.TrimSpace(q) == "" || utf8.RuneCountInString(q) > s.MaxRunes ||
		strings.ContainsFunc(q, func(c rune) bool { return unicode.IsControl(c) || unicode.In(c, unicode.Cf) }) ||
		memory.Sensitive(q) || personal.MatchString(q) {
		return ErrPrivate
	}
	if strings.Contains(q, "://") {
		if id != goals.Web || wikiTitle(strings.TrimPrefix(target, "web/"), q) == "" {
			return ErrPrivate
		}
	}
	return nil
}

func (r *Registry) Call(ctx context.Context, id, target, q string) (Report, error) {
	if err := r.Validate(id, target, q); err != nil {
		return Report{}, err
	}
	tool := r.tools[id]
	deadline, cancel := context.WithTimeout(ctx, time.Duration(tool.Describe().Seconds)*time.Second)
	defer cancel()
	if err := deadline.Err(); err != nil {
		return Report{}, err
	}
	report, err := tool.Execute(deadline, q)
	if deadline.Err() != nil {
		return Report{}, deadline.Err()
	}
	if err != nil {
		return Report{}, err
	}
	if !plain(report.Text, 8000) || len(report.Sources) > maxHits || id == goals.Web && len(report.Sources) == 0 {
		return Report{}, ErrBadReport
	}
	for _, src := range report.Sources {
		if !plain(src.Title, 200) || src.Excerpt != "" && !plain(src.Excerpt, 600) || !safeLink(src.URL) {
			return Report{}, ErrBadReport
		}
	}
	return report, nil
}

func plain(s string, limit int) bool {
	return utf8.ValidString(s) && strings.TrimSpace(s) != "" && utf8.RuneCountInString(s) <= limit && !memory.Sensitive(s) &&
		!strings.ContainsFunc(s, func(r rune) bool {
			return unicode.IsControl(r) && r != '\n' && r != '\t' || unicode.In(r, unicode.Bidi_Control)
		})
}
