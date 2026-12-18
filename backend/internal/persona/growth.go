package persona

import (
	"database/sql"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

type signal struct {
	axis  string
	delta int
	title string
	cues  []string
}

var feedback = []signal{
	{"detail", -1, "回答更简短", []string{"简短一点", "太啰嗦", "精简一点", "回答短一点", "直接说重点", "少说一点", "再短一些", "说重点"}},
	{"detail", 1, "增加解释和例子", []string{"详细一点", "说得更具体", "多举例子", "解释详细些", "多解释一下"}},
	{"warmth", 1, "增加温和的回应", []string{"温柔一点", "多关心我", "语气柔和", "别那么冷淡", "温暖一点"}},
	{"warmth", -1, "保持克制的语气", []string{"客观一点", "少点安慰", "不用安慰我", "别这么热情", "不用哄我"}},
	{"independence", 1, "更主动地提出不同意见", []string{"有独立观点", "不要迎合我", "不要附和我", "指出我的问题", "多质疑", "给出独立判断"}},
	{"independence", -1, "减少主动辩论", []string{"不要总是反驳", "少抬杠", "先听我说完"}},
	{"initiative", 1, "适时给出下一步建议", []string{"多给建议", "主动给我建议", "可以主动一点", "多提建议"}},
	{"initiative", -1, "少做额外建议", []string{"别主动建议", "不要主动建议", "别给建议", "少给建议", "不用主动建议"}},
}

func evidence(text string) (signal, bool) {
	if utf8.RuneCountInString(text) > 240 || memory.Sensitive(text) {
		return signal{}, false
	}
	var selected signal
	for _, hint := range feedback {
		for _, cue := range hint.cues {
			if !strings.Contains(text, cue) {
				continue
			}
			if selected.axis != "" {
				return signal{}, false
			}
			selected = hint
			break
		}
	}
	return selected, selected.axis != ""
}

const OpinionPrompt = "\n如材料足够，在正文之后另写三行简短内容，依次以「观点：」「依据：」「反例：」开头。观点代表你的独立判断，说明可能推翻判断的证据。缺乏依据时省略，不要猜测用户偏好。"

func parseOpinion(text string) (string, Event, bool) {
	lines := strings.Split(strings.TrimSpace(text), "\n")
	if len(lines) < 4 {
		return text, Event{}, false
	}
	values := make([]string, 3)
	for i, label := range []string{"观点：", "依据：", "反例："} {
		s := strings.TrimSpace(lines[len(lines)-3+i])
		value, ok := strings.CutPrefix(s, label)
		value = strings.TrimSpace(value)
		if !ok || value == "" || utf8.RuneCountInString(value) > 320 || strings.ContainsFunc(value, unicode.IsControl) || memory.Sensitive(value) {
			return text, Event{}, false
		}
		values[i] = value
	}
	body := strings.TrimSpace(strings.Join(lines[:len(lines)-3], "\n"))
	if body == "" {
		return text, Event{}, false
	}
	return body, Event{Kind: "opinion", Title: values[0], Basis: values[1], Counter: values[2]}, true
}

func SplitOpinion(text string, requested bool) (string, *Event) {
	if requested {
		if body, view, ok := parseOpinion(text); ok {
			return body, &view
		}
	}
	return text, nil
}

// Review runs inside the transaction publishing the source-linked draft.
// A source can propose a bounded adjustment, never a new action or permission.
func Review(tx *sql.Tx, owner, run string, version int, sources []memory.Source, view *Event, now time.Time) (int, error) {
	if version == 0 || len(sources) == 0 {
		return 0, nil
	}
	state, err := load(tx, owner, now, false)
	if err != nil {
		return 0, err
	}
	c := state.Settings
	if c.Version != version || !c.Enabled {
		return 0, nil
	}
	var pending int
	if err = tx.QueryRow("SELECT count(*) FROM persona_events WHERE owner=? AND state='pending'", owner).Scan(&pending); err != nil {
		return 0, err
	}
	if pending >= 20 {
		return 0, nil
	}
	inserted := 0
	add := func(e Event) error {
		if inserted >= 3 || pending+inserted >= 20 {
			return nil
		}
		res, err := tx.Exec(`INSERT INTO persona_events(id,owner,kind,source,run,axis,delta,state,title,basis,counter,created,updated)
            SELECT ?,?,?,?,?,?,?,'pending',?,?,?,?,? WHERE EXISTS(
                SELECT 1 FROM dream_sources WHERE id=? AND owner=? AND run=? AND state='running')
            ON CONFLICT DO NOTHING`, storage.ID(), owner, e.Kind, e.Source, run, e.Axis, e.Delta, e.Title, e.Basis, e.Counter,
			now.UnixMilli(), now.UnixMilli(), e.Source, owner, run)
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		inserted += int(n)
		return err
	}
	if c.Opinions && view != nil && (sources[0].Category == "reflection" || sources[0].Category == "research") {
		view.Source = sources[0].ID
		if err = add(*view); err != nil {
			return 0, err
		}
	}
	if c.Growth {
		hints := map[string]Event{}
		ambiguous := map[string]bool{}
		for _, src := range sources {
			if src.Category != "reflection" && src.Chat == "" {
				continue
			}
			hint, ok := evidence(src.Text)
			if !ok || c.Locks[hint.axis] {
				continue
			}
			if previous, found := hints[hint.axis]; found && previous.Delta != hint.delta {
				ambiguous[hint.axis] = true
			}
			hints[hint.axis] = Event{Source: src.ID, Kind: "style", Axis: hint.axis, Delta: hint.delta,
				Title: hint.title, Basis: "整理时识别到明确的表达偏好。可打开原始反馈核对，接受后调整一级。"}
		}
		for _, axis := range dimensions {
			h, ok := hints[axis]
			if !ok || ambiguous[axis] || state.Current[axis]+h.Delta < 0 || state.Current[axis]+h.Delta > 4 {
				continue
			}
			var exists bool
			if err = tx.QueryRow(`SELECT EXISTS(SELECT 1 FROM persona_events WHERE owner=? AND axis=? AND
                (state='pending' OR state='dismissed' AND updated>?))`, owner, axis, now.Add(-7*24*time.Hour).UnixMilli()).Scan(&exists); err != nil {
				return 0, err
			}
			if !exists {
				if err = add(h); err != nil {
					return 0, err
				}
			}
		}
	}
	if inserted > 0 {
		_, err = tx.Exec("UPDATE personas SET version=version+1 WHERE owner=?", owner)
	}
	return inserted, err
}
