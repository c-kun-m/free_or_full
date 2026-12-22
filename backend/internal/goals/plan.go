// Package goals stores explicit user objectives and bounded, resumable plans.
// A generated suggestion is data. Only the paired owner can activate a plan.
package goals

import (
	"errors"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

const (
	Manual        = "checklist"
	Outline       = "outline"
	Library       = "library"
	HybridLibrary = "library_hybrid"
	Web           = "web"
	Codex         = "codex"
	MaxSteps      = 5
	MaxAttempts   = 12
)

var (
	Invalid   = errors.New("invalid goal")
	Conflict  = errors.New("stale or unavailable goal")
	Duplicate = errors.New("equivalent goal already open")
	requestID = regexp.MustCompile(`^[A-Za-z0-9_-]{1,100}$`)
)

type Input struct {
	Request   string   `json:"request_id"`
	Title     string   `json:"title"`
	Criterion string   `json:"criterion,omitempty"`
	Method    string   `json:"method"`
	Questions []string `json:"questions,omitempty"`
	Priority  int      `json:"priority"`
	Days      int      `json:"days,omitempty"`
}

type Command struct {
	Version int    `json:"version"`
	Action  string `json:"action"`
	// The user reviewed this particular route and this exact plan.
	Policy int    `json:"policy_version,omitempty"`
	Step   int    `json:"step,omitempty"`
	Plan   *Input `json:"plan,omitempty"`
}

type Reference struct {
	Title   string `json:"title"`
	URL     string `json:"url,omitempty"`
	Excerpt string `json:"excerpt,omitempty"`
}

type Step struct {
	Number   int         `json:"number"`
	Question string      `json:"question"`
	After    int         `json:"after,omitempty"`
	State    string      `json:"state"`
	Attempts int         `json:"attempts"`
	Result   string      `json:"result,omitempty"`
	Sources  []Reference `json:"sources,omitempty"`
	Run      string      `json:"run_id,omitempty"`
	Model    string      `json:"model,omitempty"`
	Finished int64       `json:"finished_ms,omitempty"`
}

type Goal struct {
	ID        string `json:"id"`
	Version   int    `json:"version"`
	Title     string `json:"title"`
	Criterion string `json:"criterion,omitempty"`
	Method    string `json:"method"`
	Origin    string `json:"origin,omitempty"`
	Priority  int    `json:"priority"`
	State     string `json:"state"`
	Reason    string `json:"reason,omitempty"`
	Steps     []Step `json:"steps"`
	Completed int    `json:"completed"`
	Attempts  int    `json:"attempts"`
	Created   int64  `json:"created_ms"`
	Updated   int64  `json:"updated_ms"`
	Expires   int64  `json:"expires_ms"`
	// Scheduled dispatch is bound to a specific saved policy. Editing the
	// plan removes permission even when the new text looks very similar.
	Automatic bool   `json:"automatic"`
	Policy    int    `json:"policy_version,omitempty"`
	Model     string `json:"model,omitempty"`
	Window    string `json:"last_window,omitempty"`
}

func validText(s string, n int) bool {
	return utf8.ValidString(s) && utf8.RuneCountInString(s) <= n && !memory.Sensitive(s) &&
		!strings.ContainsFunc(s, func(r rune) bool { return unicode.IsControl(r) && r != '\n' && r != '\t' })
}

func normalize(s string) string { return strings.Join(strings.Fields(s), " ") }

// Each part is an explicit, reviewable input. Splitting at sentence
// boundaries is deterministic and never invents private queries or tools.
func Decompose(title string) []string {
	parts := strings.FieldsFunc(title, func(r rune) bool { return strings.ContainsRune("\n;；。？！?!", r) })
	if len(parts) > MaxSteps {
		return []string{normalize(title)}
	}
	seen := map[string]bool{}
	var out []string
	for _, p := range parts {
		text := normalize(p)
		if text != "" && !seen[text] {
			out = append(out, text)
			seen[text] = true
		}
	}
	return out
}

func Build(in Input, at time.Time) (Goal, error) {
	var g Goal
	title := normalize(in.Title)
	criterion := normalize(in.Criterion)
	if title == "" || !validText(in.Title, 240) || !validText(in.Criterion, 300) ||
		in.Priority < 0 || in.Priority > 2 || in.Days < 0 || in.Days > 30 {
		return g, Invalid
	}
	switch in.Method {
	case Manual, Outline, Library, HybridLibrary, Web, Codex:
	default:
		return g, Invalid
	}
	if in.Days == 0 {
		in.Days = 7
	}
	qs := in.Questions
	if len(qs) == 0 {
		qs = Decompose(in.Title)
	}
	if len(qs) == 0 || len(qs) > MaxSteps {
		return g, Invalid
	}
	seen := map[string]bool{}
	for i, q := range qs {
		clean := normalize(q)
		if !validText(q, 240) || clean == "" || seen[strings.ToLower(clean)] {
			return Goal{}, Invalid
		}
		g.Steps = append(g.Steps, Step{Number: i + 1, After: i, Question: clean, State: "queued"})
		seen[strings.ToLower(clean)] = true
	}
	g.ID = storage.ID()
	g.Title = title
	g.Criterion = criterion
	g.Method = in.Method
	g.Version = 1
	g.Priority = in.Priority
	g.State = "ready"
	g.Created = at.UnixMilli()
	g.Updated = g.Created
	g.Expires = at.AddDate(0, 0, in.Days).UnixMilli()
	return g, nil
}

func (g *Goal) disarm() {
	g.Automatic = false
	g.Model = ""
	g.Policy = 0
}
func (g Goal) Next() (Step, bool) {
	if g.Completed < 0 || g.Completed >= len(g.Steps) {
		return Step{}, false
	}
	s := g.Steps[g.Completed]
	if s.After != g.Completed || s.Number != g.Completed+1 || (s.After > 0 && g.Steps[s.After-1].State != "done") {
		return Step{}, false
	}
	return s, true
}
func (g *Goal) Change(c Command, at time.Time, model string) error {
	if g.Version != c.Version || g.State == "done" || g.State == "cancelled" {
		return Conflict
	}
	if c.Action != "replan" && c.Plan != nil {
		return Invalid
	}
	switch c.Action {
	case "pause":
		if g.State != "ready" && g.State != "running" {
			return Conflict
		}
		if g.State == "running" {
			g.Steps[g.Completed].State = "held"
			g.Reason = "interrupted"
		}
		g.State = "paused"
		g.disarm()
	case "cancel":
		if g.State == "running" {
			g.Steps[g.Completed].State = "held"
		}
		g.State = "cancelled"
		g.disarm()
	case "resume", "retry", "accept":
		expected := map[string]string{"resume": "paused", "retry": "held", "accept": "proposed"}[c.Action]
		if g.State != expected || g.Attempts >= MaxAttempts || at.UnixMilli() >= g.Expires {
			return Conflict
		}
		g.State = "ready"
		g.Reason = ""
		g.Steps[g.Completed].State = "queued"
		g.disarm()
	case "arm":
		if g.State != "ready" || g.Method == Manual || c.Policy <= 0 || model == "" || at.UnixMilli() >= g.Expires {
			return Conflict
		}
		g.Policy = c.Policy
		g.Model = model
		g.Automatic = true
		g.Reason = ""
	case "disarm":
		if g.State != "ready" {
			return Conflict
		}
		g.disarm()
	case "check":
		if g.Method != Manual || g.State != "ready" || c.Step != g.Completed+1 || at.UnixMilli() >= g.Expires {
			return Conflict
		}
		s := &g.Steps[g.Completed]
		s.State = "done"
		s.Finished = at.UnixMilli()
		g.Completed++
		if g.Completed == len(g.Steps) {
			g.State = "done"
		}
	case "replan":
		if g.State == "running" || c.Plan == nil || g.Attempts >= MaxAttempts {
			return Conflict
		}
		next, err := Build(*c.Plan, at)
		if err != nil {
			return err
		}
		next.ID = g.ID
		next.Created = g.Created
		next.Version = g.Version
		next.Origin = g.Origin
		next.Attempts = g.Attempts
		next.Window = g.Window
		// Retain only matching completed steps in the same scope.
		if g.Method == next.Method && g.Title == next.Title && g.Criterion == next.Criterion {
			for i := 0; i < min(len(next.Steps), g.Completed); i++ {
				if next.Steps[i].Question != g.Steps[i].Question {
					break
				}
				next.Steps[i] = g.Steps[i]
				next.Completed++
			}
			if next.Completed == len(next.Steps) {
				next.State = "done"
			}
		}
		*g = next
	default:
		return Invalid
	}
	return nil
}

func (g *Goal) Begin(run, window, model string, version, policy int, at time.Time) error {
	s, ok := g.Next()
	if !ok || g.Version != version || g.State != "ready" || s.State != "queued" || at.UnixMilli() >= g.Expires ||
		g.Attempts >= MaxAttempts || g.Method == Manual || run == "" || model == "" || policy <= 0 {
		return Conflict
	}
	if window != "" {
		if !g.Automatic || g.Policy != policy || g.Model != model || g.Window >= window {
			return Conflict
		}
		g.Window = window
	}
	g.Attempts++
	g.State = "running"
	g.Reason = ""
	step := &g.Steps[g.Completed]
	step.Attempts++
	step.State = "running"
	step.Model = model
	step.Run = run
	return nil
}

func (g *Goal) Finish(run, result string, refs []Reference, reason string, deferUntilNext bool, at time.Time) error {
	step, ok := g.Next()
	if !ok || g.State != "running" || step.Run != run {
		return Conflict
	}
	if at.UnixMilli() >= g.Expires {
		reason = "expired"
		deferUntilNext = false
	}
	if reason == "" && (normalize(result) == "" || !validText(result, 8000) || len(refs) > 5) {
		reason = "invalid_result"
	}
	s := &g.Steps[g.Completed]
	s.Finished = at.UnixMilli()
	g.Reason = reason
	if reason != "" {
		if deferUntilNext {
			g.State = "ready"
			s.State = "queued"
			// Reservation was denied before any tool/model ran.
			g.Attempts--
			s.Attempts--
		} else {
			g.State = "held"
			s.State = "held"
			g.disarm()
		}
		return nil
	}
	s.State = "done"
	s.Result = result
	s.Sources = refs
	g.Completed++
	g.State = "ready"
	if g.Completed == len(g.Steps) {
		g.State = "done"
		g.disarm()
	} else if g.Attempts >= MaxAttempts {
		g.State = "held"
		g.Reason = "step_limit"
		g.disarm()
	}
	return nil
}
