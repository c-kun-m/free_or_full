package persona

import (
	"database/sql"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

func fixture(t *testing.T) (*Store, *memory.Store, Settings) {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "persona.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	_, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'01'),('b','b',x'02')")
	if err != nil {
		t.Fatal(err)
	}
	m, err := memory.Open(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	s, err := Open(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	c := standard()
	c.Enabled = true
	c.Growth = true
	c.Opinions = true
	return s, m, c
}
func feedbackBatch(t *testing.T, m *memory.Store, s *Store, c Settings, at time.Time, texts ...string) (State, []memory.Source) {
	t.Helper()
	var sources []memory.Source
	for _, text := range texts {
		item, e := m.Enqueue("a", memory.Note{Request: storage.ID(), Category: "reflection", Text: text})
		if e != nil {
			t.Fatal(e)
		}
		sources = append(sources, item)
	}
	tx, e := s.db.Begin()
	if e != nil {
		t.Fatal(e)
	}
	defer tx.Rollback()
	run := storage.ID()
	if e = memory.Claim(tx, "a", run, sources); e != nil {
		t.Fatal(e)
	}
	if _, e = Review(tx, "a", run, c.Version, sources, nil, at); e != nil {
		t.Fatal(e)
	}
	if e = memory.Finish(tx, "a", run, "processed"); e != nil {
		t.Fatal(e)
	}
	if e = tx.Commit(); e != nil {
		t.Fatal(e)
	}
	v, e := s.Get("a", at)
	if e != nil {
		t.Fatal(e)
	}
	return v, sources
}
func TestPersonalityIsScopedToExplicitConsentAndEvidence(t *testing.T) {
	s, m, c := fixture(t)
	now := time.Now()
	if text, e := s.Style("a", now); e != nil || text != "" {
		t.Fatal(text, e)
	}
	v, e := s.Save("a", c, now)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.Save("a", c, now); e != Conflict {
		t.Fatal(e)
	}
	v, src := feedbackBatch(t, m, s, v.Settings, now, "请简短一点，原始秘密是梨子树")
	if len(v.Events) != 1 || v.Current["detail"] != 2 || v.Mood != "steady" || strings.Contains(v.Events[0].Basis, "梨子树") {
		t.Fatal(v)
	}
	before := v.Settings.Version
	cmd := Command{Action: "accept", ID: v.Events[0].ID, Version: before}
	v, e = s.Change("a", cmd, now)
	if e != nil || v.Current["detail"] != 1 || v.Mood != "focused" || v.Until <= now.UnixMilli() {
		t.Fatal(v, e)
	}
	text, e := s.Style("a", now)
	if e != nil || !strings.Contains(text, "简要回答") || strings.Contains(text, "梨子树") {
		t.Fatal(text, e)
	}
	if _, e = s.Change("a", cmd, now); e != Conflict {
		t.Fatal("double accept", e)
	}
	cmd.Version = 0
	if _, e = s.Change("b", cmd, now); !errors.Is(e, sql.ErrNoRows) {
		t.Fatal(e)
	}
	later, e := s.Get("a", now.Add(7*time.Hour))
	if e != nil || later.Mood != "steady" || later.Current["detail"] != 1 {
		t.Fatal(later, e)
	}
	if _, e = m.Remove("a", src[0].ID, true); e != nil {
		t.Fatal(e)
	}
	after, e := s.Get("a", now)
	if e != nil || after.Current["detail"] != 2 || len(after.Events) != 0 || after.Settings.Version <= v.Settings.Version {
		t.Fatal(after, e)
	}
}
func TestLockRevertSuppressionAndReset(t *testing.T) {
	s, m, c := fixture(t)
	now := time.Now()
	c.Locks["detail"] = true
	v, e := s.Save("a", c, now)
	if e != nil {
		t.Fatal(e)
	}
	v, _ = feedbackBatch(t, m, s, v.Settings, now, "希望回答短一点", "多给建议", "别给建议")
	if len(v.Events) != 0 {
		t.Fatal(v)
	}
	v, _ = feedbackBatch(t, m, s, v.Settings, now, "希望语气柔和一点")
	if len(v.Events) != 1 {
		t.Fatal(v)
	}
	id := v.Events[0].ID
	for _, action := range []string{"accept", "revert"} {
		v, e = s.Change("a", Command{Version: v.Settings.Version, ID: id, Action: action}, now)
		if e != nil {
			t.Fatal(e)
		}
	}
	if v.Current["warmth"] != 2 {
		t.Fatal(v)
	}
	v, _ = feedbackBatch(t, m, s, v.Settings, now, "不要迎合我")
	if len(v.Events) != 2 {
		t.Fatal(v)
	}
	v, e = s.Change("a", Command{Version: v.Settings.Version, ID: v.Events[0].ID, Action: "decline"}, now)
	if e != nil {
		t.Fatal(e)
	}
	v, _ = feedbackBatch(t, m, s, v.Settings, now, "不要迎合我")
	if len(v.Events) != 2 {
		t.Fatal("immediate repeat after rejection")
	}
	v, e = s.Change("a", Command{Action: "reset", Version: v.Settings.Version}, now)
	if e != nil || v.Settings.Enabled || len(v.Events) > 0 || len(v.Settings.Locks) > 0 {
		t.Fatal(v, e)
	}
}
func TestValidateAndOpinionShape(t *testing.T) {
	s, _, c := fixture(t)
	c.Base["detail"] = 7
	if _, err := s.Save("a", c, time.Now()); err != Invalid {
		t.Fatal(err)
	}
	body, event := SplitOpinion("摘要\n观点：先去实测\n依据：样本太小\n反例：如果样本已完整就不用", true)
	if body != "摘要" || event == nil || event.Counter == "" {
		t.Fatal(body, event)
	}
	incomplete := "摘要\n观点：购买\n依据：缺少反证"
	if text, v := SplitOpinion(incomplete, true); text != incomplete || v != nil {
		t.Fatal(text, v)
	}
}
