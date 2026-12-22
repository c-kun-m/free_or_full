package memory

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/retrieval"
	"phoneassistant/internal/storage"
)

type indexProbe struct {
	name, revision string
	batches        [][]string
	before, after  func()
	fail           int
}

func (p *indexProbe) ModelsForIndex() retrieval.Models             { return retrieval.Models{Vector: p.name} }
func (p *indexProbe) Revision(ctx context.Context) (string, error) { return p.revision, ctx.Err() }
func (p *indexProbe) Encode(ctx context.Context, rev string, texts []string, allowed func() bool) ([][]float64, error) {
	if p.revision != rev {
		return nil, retrieval.ErrUnavailable
	}
	if p.before != nil {
		p.before()
	}
	if !allowed() {
		return nil, retrieval.ErrChanged
	}
	p.batches = append(p.batches, slices.Clone(texts))
	if p.fail == len(p.batches) {
		return nil, retrieval.ErrUnavailable
	}
	out := make([][]float64, len(texts))
	for j, s := range texts {
		if strings.Contains(s, "桑葚") || strings.Contains(s, "深紫色的果实") {
			out[j] = []float64{1, 0}
		} else {
			out[j] = []float64{0, 1}
		}
	}
	if p.after != nil {
		p.after()
	}
	return out, ctx.Err()
}

type indexFixture struct {
	*testing.T
	db    *storage.Store
	store *Store
	model *indexProbe
	index *VectorIndex
	path  string
}

func fixtureIndex(t *testing.T) *indexFixture {
	t.Helper()
	f := &indexFixture{T: t, path: filepath.Join(t.TempDir(), "personal.sqlite"), model: &indexProbe{name: "local/test", revision: "one"}}
	f.reopen()
	t.Cleanup(func() { f.db.DB.Close() })
	if _, err := f.db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','first',x'01'),('b','second',x'02')"); err != nil {
		t.Fatal(err)
	}
	return f
}
func (f *indexFixture) reopen() {
	if f.db != nil {
		f.db.DB.Close()
	}
	var err error
	if f.db, err = storage.Open(f.path); err != nil {
		f.Fatal(err)
	}
	if f.store, err = Open(f.db.DB); err != nil {
		f.Fatal(err)
	}
	f.index = NewVectorIndex(f.db.DB, f.model)
}
func (f *indexFixture) add(owner, text string, p *Profile) Entry {
	f.Helper()
	item, err := f.store.Save(owner, "", Edit{Text: text, Profile: p})
	if err != nil {
		f.Fatal(err)
	}
	return item
}
func (f *indexFixture) status() IndexStatus {
	f.Helper()
	s, err := f.index.Status(f.Context(), "a")
	if err != nil {
		f.Fatal(err)
	}
	return s
}
func (f *indexFixture) build() IndexStatus {
	f.Helper()
	s, err := f.index.Build(f.Context(), "a", f.status().Snapshot)
	if err != nil {
		f.Fatal(err)
	}
	return s
}
func (f *indexFixture) exec(q string, args ...any) {
	f.Helper()
	if _, err := f.db.DB.Exec(q, args...); err != nil {
		f.Fatal(err)
	}
}

func TestVectorIndexLifecycleAndNoDuplicatePlaintext(t *testing.T) {
	f := fixtureIndex(t)
	if s := f.status(); !s.Enabled || s.Ready || s.Eligible != 0 || s.Stored != 0 {
		t.Fatal(s)
	}
	p := defaults()
	p.Tags = []string{"内部提示"}
	a := f.add("a", "桑葚挂满枝头。", &p)
	b := f.add("a", "门前放着报纸。", nil)
	f.add("b", "另一台设备", nil)
	s := f.build()
	if !s.Ready || s.Eligible != 2 || s.Indexed != 2 || s.Stored != 2 || len(f.model.batches) != 1 || !slices.Contains(f.model.batches[0], a.Text) {
		t.Fatal(s, f.model.batches)
	}
	raw, _ := json.Marshal(s)
	if strings.Contains(string(raw), a.Text) || strings.Contains(string(raw), "内部提示") || strings.Contains(string(raw), a.ID) {
		t.Fatal("data in status")
	}
	if _, err := f.index.Search(t.Context(), "b", s.Snapshot, "别人的", nil); !errors.Is(err, Conflict) {
		t.Fatal(err)
	}
	var persisted int
	if err := f.db.DB.QueryRow("SELECT sum(length(data)) FROM memory_vectors").Scan(&persisted); err != nil || persisted != 16 {
		t.Fatal("expected two vector blobs", err, persisted)
	}
	f.reopen()
	if again := f.build(); again.Snapshot != s.Snapshot || len(f.model.batches) != 1 {
		t.Fatal("rebuilt unchanged documents", again)
	}
	q := "深紫色的果实"
	answer, err := f.index.Search(t.Context(), "a", s.Snapshot, q, nil)
	if err != nil || !answer.Dense || !slices.Equal(answer.Facts, []string{a.Text}) || !answer.Allowed() || len(f.model.batches) != 2 || !slices.Equal(f.model.batches[1], []string{q}) {
		t.Fatal(answer.Facts, err, f.model.batches)
	}
	if _, err = f.store.Save("a", a.ID, Edit{Text: "更新的桑葚", Version: a.Version}); err != nil {
		t.Fatal(err)
	}
	if answer.Allowed() {
		t.Fatal("dispatch after edit")
	}
	if next := f.status(); next.Ready || next.Indexed != 1 || next.Stored != 1 || next.Snapshot == s.Snapshot {
		t.Fatal(next)
	}
	if _, err = f.index.Search(t.Context(), "a", s.Snapshot, q, nil); !errors.Is(err, Conflict) {
		t.Fatal("stale search", err)
	}
	s = f.build()
	if len(f.model.batches) != 3 || !slices.Equal(f.model.batches[2], []string{"更新的桑葚"}) {
		t.Fatal("nonincremental", f.model.batches)
	}
	if _, err = f.store.Remove("a", b.ID, false); err != nil {
		t.Fatal(err)
	}
	if next := f.status(); !next.Ready || next.Stored != 1 || next.Snapshot == s.Snapshot {
		t.Fatal("deletion not reflected", next)
	}
	if _, err = f.index.Clear(t.Context(), "a", s.Snapshot); !errors.Is(err, Conflict) {
		t.Fatal("stale clear", err)
	}
	disabled := NewVectorIndex(f.db.DB, nil)
	stat, err := disabled.Status(t.Context(), "a")
	if err != nil || stat.Enabled || stat.Ready || stat.Stored != 1 {
		t.Fatal("disabled", err, stat)
	}
	cleared, err := disabled.Clear(t.Context(), "a", stat.Snapshot)
	if err != nil || cleared.Stored != 0 || cleared.Eligible != 1 || f.status().Ready {
		t.Fatal(cleared, err)
	}
}

func TestVectorPrivacyPolicyAndPruning(t *testing.T) {
	f := fixtureIndex(t)
	public := f.add("a", "公开记忆", nil)
	p := defaults()
	p.Private = true
	f.add("a", "私人内容", &p)
	p = defaults()
	p.Certainty = "tentative"
	f.add("a", "待核实内容", &p)
	p = defaults()
	p.Expires = time.Now().Add(-time.Minute).UnixMilli()
	f.add("a", "过期内容", &p)
	tx, err := f.db.DB.Begin()
	if err != nil {
		t.Fatal(err)
	}
	if err = Draft(tx, "a", "run", "reflection", "待审核记录", false); err != nil {
		tx.Rollback()
		t.Fatal(err)
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	local := f.add("a", "本地可见", nil)
	f.exec("UPDATE memories SET local_only=1 WHERE id=?", local.ID)
	archive := f.add("a", "已封存内容", nil)
	if _, err = f.store.Manage("a", archive.ID, Manage{Action: "archive", Version: 1}); err != nil {
		t.Fatal(err)
	}
	f.add("b", "属于另一台手机", nil)
	if s := f.build(); s.Eligible != 1 || len(f.model.batches) != 1 || !slices.Equal(f.model.batches[0], []string{public.Text}) {
		t.Fatal(s, f.model.batches)
	}
	p = defaults()
	p.Topic = "口味"
	p.Value = "甜"
	f.add("a", "选择甜口", &p)
	if s := f.build(); s.Stored != 2 {
		t.Fatal(s)
	}
	p.Value = "咸"
	p.Private = true
	f.add("a", "选择咸口", &p)
	if s := f.status(); s.Eligible != 1 || s.Stored != 1 {
		t.Fatal("conflict retained", s)
	}
	p = defaults()
	p.Private = true
	if _, err = f.store.Save("a", public.ID, Edit{Text: public.Text, Version: public.Version, Profile: &p}); err != nil {
		t.Fatal(err)
	}
	if s := f.build(); s.Eligible != 0 || s.Stored != 0 || len(f.model.batches) != 2 {
		t.Fatal(s)
	}
}

func TestVectorBuildAtomicityAndSpaceChange(t *testing.T) {
	f := fixtureIndex(t)
	for n := range BuildLimit + 3 {
		f.add("a", fmt.Sprintf("资料 %d", n), nil)
	}
	f.model.fail = 2
	if _, err := f.index.Build(t.Context(), "a", f.status().Snapshot); err == nil || f.status().Stored != 0 {
		t.Fatal("partial batch committed")
	}
	s := f.build()
	if s.Ready || s.Stored != BuildLimit || s.Indexed != BuildLimit || len(f.model.batches) != 2+BuildLimit/retrieval.MaxBatch {
		t.Fatal(s)
	}
	if _, err := f.index.Search(t.Context(), "a", s.Snapshot, "资料", nil); !errors.Is(err, Conflict) {
		t.Fatal("partial index exposed", err)
	}
	s = f.build()
	if !s.Ready || len(f.model.batches[len(f.model.batches)-1]) != 3 {
		t.Fatal(s)
	}
	f.model.revision = "two"
	ans, err := f.index.Search(t.Context(), "a", s.Snapshot, "资料", nil)
	if err != nil || ans.Dense || len(ans.Facts) == 0 {
		t.Fatal("old space used", err)
	}
	s = f.build()
	if s.Stored != BuildLimit || s.Ready {
		t.Fatal("mixed versions", s)
	}
	f.model.name = "another"
	if s = f.status(); s.Stored != BuildLimit || s.Indexed != 0 || s.Ready {
		t.Fatal(s)
	}
	if _, err = f.index.Build(t.Context(), "a", "bad"); !errors.Is(err, Invalid) {
		t.Fatal(err)
	}
}

func TestCorpusTracksAuthorizationSeparatelyFromBuildProgress(t *testing.T) {
	f := fixtureIndex(t)
	for n := range BuildLimit + 1 {
		f.add("a", fmt.Sprintf("素材 %d", n), nil)
	}
	first := f.status()
	a := f.build()
	b := f.build()
	if len(first.Corpus) != 64 || first.Corpus != a.Corpus || a.Corpus != b.Corpus ||
		first.Snapshot == a.Snapshot || a.Snapshot == b.Snapshot || !b.Ready {
		t.Fatal(first, a, b)
	}
	if _, err := f.index.Build(t.Context(), "a", b.Corpus); !errors.Is(err, Conflict) {
		t.Fatal("source fingerprint cannot be used as a build grant", err)
	}
	f.add("b", "另一个设备", nil)
	if f.status().Corpus != b.Corpus {
		t.Fatal("unrelated owner changed corpus")
	}
	f.add("a", "新增的内容", nil)
	changed := f.status()
	if changed.Corpus == b.Corpus || changed.Snapshot == b.Snapshot {
		t.Fatal("new source did not invalidate build continuation")
	}
	f.model.name = "another"
	if f.status().Corpus == changed.Corpus {
		t.Fatal("model change did not invalidate build continuation")
	}
}

func TestInvalidatedBuildCannotResurrectIndex(t *testing.T) {
	for _, what := range []string{"clear", "revoke", "edit", "cancel", "delete-before", "delete-after", "archive"} {
		t.Run(what, func(t *testing.T) {
			f := fixtureIndex(t)
			if what != "delete-before" && what != "delete-after" {
				f.add("a", "第一条", nil)
				f.build()
			}
			a := f.add("a", "第二条", nil)
			s := f.status()
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			action := func() {
				var err error
				switch what {
				case "clear":
					_, err = f.index.Clear(t.Context(), "a", s.Snapshot)
				case "revoke":
					err = f.db.Revoke("a")
				case "edit":
					_, err = f.store.Save("a", a.ID, Edit{Version: a.Version, Text: "已被改动"})
				case "cancel":
					cancel()
				case "delete-before", "delete-after":
					_, err = f.store.Remove("a", a.ID, false)
				case "archive":
					_, err = f.store.Manage("a", a.ID, Manage{Action: "archive", Version: a.Version})
				}
				if err != nil {
					t.Fatal(err)
				}
			}
			if what == "delete-before" {
				f.model.before = action
			} else {
				f.model.after = action
			}
			if _, err := f.index.Build(ctx, "a", s.Snapshot); err == nil {
				t.Fatal("invalidation ignored")
			}
			if what == "delete-before" && len(f.model.batches) != 0 {
				t.Fatal("sent after deletion")
			}
			var persisted int
			if err := f.db.DB.QueryRow("SELECT count(*) FROM memory_vectors WHERE id=?", a.ID).Scan(&persisted); err != nil || persisted != 0 {
				t.Fatal(err, persisted)
			}
			if what == "revoke" {
				if _, err := f.index.Status(t.Context(), "a"); !errors.Is(err, sql.ErrNoRows) {
					t.Fatal(err)
				}
				if err := f.db.DB.QueryRow("SELECT count(*) FROM memory_vectors").Scan(&persisted); err != nil || persisted != 0 {
					t.Fatal("revoked vectors", persisted)
				}
			}
		})
	}
}

func TestExpiryInvalidatesBothGuardAndStoredVector(t *testing.T) {
	f := fixtureIndex(t)
	p := defaults()
	p.Expires = time.Now().Add(650 * time.Millisecond).UnixMilli()
	f.add("a", "桑葚", &p)
	s := f.build()
	got, err := f.index.Search(t.Context(), "a", s.Snapshot, "桑葚", nil)
	if err != nil || len(got.Facts) != 1 || !got.Allowed() {
		t.Fatal(err)
	}
	time.Sleep(time.Until(time.UnixMilli(p.Expires).Add(10 * time.Millisecond)))
	if got.Allowed() {
		t.Fatal("expired excerpt released")
	}
	if s = f.status(); s.Ready || s.Eligible != 0 || s.Stored != 0 {
		t.Fatal(s)
	}
}

func TestVectorSourceAttributionCorruptionAndClearIsolation(t *testing.T) {
	f := fixtureIndex(t)
	original := strings.Repeat("备注", 300) + "桑葚长在小巷口。"
	a := f.add("a", original, nil)
	f.add("b", "无关的另一份记录", nil)
	b, err := f.index.Status(t.Context(), "b")
	if err != nil {
		t.Fatal(err)
	}
	b, err = f.index.Build(t.Context(), "b", b.Snapshot)
	if err != nil || !b.Ready {
		t.Fatal(err)
	}
	s := f.build()
	got, err := f.index.Search(t.Context(), "a", s.Snapshot, "深紫色的果实", nil)
	if s.Eligible != 1 || s.Passages < 3 || err != nil || len(got.Facts) != 1 || !strings.Contains(got.Facts[0], "桑葚") || !strings.HasSuffix(original, got.Facts[0]) {
		t.Fatal(s, err, got.Facts)
	}
	f.exec("UPDATE memory_vectors SET data=zeroblob(8) WHERE id=? AND part=0", a.ID)
	if st := f.status(); st.Ready || st.Indexed != s.Passages-1 {
		t.Fatal(st)
	}
	if st := f.build(); !st.Ready || len(f.model.batches[len(f.model.batches)-1]) != 1 {
		t.Fatal(st)
	}
	if _, err = f.index.Clear(t.Context(), "a", f.status().Snapshot); err != nil {
		t.Fatal(err)
	}
	if st, err := f.index.Status(t.Context(), "b"); err != nil || !st.Ready || st.Snapshot != b.Snapshot {
		t.Fatal(st, err)
	}
}

func TestCandidateLookupChecksOwnerContentAndEligibilityAfterRanking(t *testing.T) {
	f := fixtureIndex(t)
	secret := defaults()
	secret.Private = true
	f.add("a", "桑葚私有来源", &secret)
	f.add("b", "桑葚来自别人的手机", nil)
	for n := range 7 {
		f.add("a", fmt.Sprintf("第%d条桑葚记录", n), nil)
	}
	s := f.build()
	query := "深紫色的果实"
	if _, err := f.index.Lookup(t.Context(), "b", s.Snapshot, query); !errors.Is(err, Conflict) {
		t.Fatal("shared lookup snapshot", err)
	}
	result, err := f.index.Lookup(t.Context(), "a", s.Snapshot, query)
	if err != nil || !result.Semantic || len(result.Excerpts) != 4 {
		t.Fatal(result, err)
	}
	for _, text := range result.Excerpts {
		if !strings.HasPrefix(text, "第") {
			t.Fatal("private lookup result")
		}
	}
	f.model.after = func() {
		if _, err := f.index.Clear(t.Context(), "a", s.Snapshot); err != nil {
			t.Fatal(err)
		}
	}
	result, err = f.index.Lookup(t.Context(), "a", s.Snapshot, query)
	if !errors.Is(err, Conflict) || len(result.Excerpts) != 0 {
		t.Fatal("in-flight stale lookup", result, err)
	}
}

func TestIndexCapacityAndConcurrentBuild(t *testing.T) {
	f := fixtureIndex(t)
	f.add("a", "归档", nil)
	started, release := make(chan struct{}), make(chan struct{})
	f.model.before = func() { close(started); <-release }
	results := make(chan error, 1)
	s := f.status()
	go func() { _, err := f.index.Build(t.Context(), "a", s.Snapshot); results <- err }()
	<-started
	if _, err := f.index.Build(t.Context(), "a", s.Snapshot); !errors.Is(err, ErrBuilding) {
		close(release)
		t.Fatal(err)
	}
	// A model call is in progress, so a SQLite transaction would deadlock.
	if _, err := f.index.Status(t.Context(), "a"); err != nil {
		close(release)
		t.Fatal(err)
	}
	close(release)
	if err := <-results; err != nil {
		t.Fatal(err)
	}
	f.model.before = nil
	f.exec("WITH RECURSIVE series(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM series WHERE n<?) INSERT INTO memories(id,owner,category,body,state,version,updated) SELECT 'bulk'||n,'a','fact','内容'||n,'confirmed',1,'2026-01-01' FROM series", IndexLimit)
	s = f.status()
	if !s.Overflow || s.Ready {
		t.Fatal(s)
	}
	if _, err := f.index.Build(t.Context(), "a", s.Snapshot); !errors.Is(err, ErrIndexFull) || len(f.model.batches) != 1 {
		t.Fatal(err)
	}
	if _, err := f.index.Clear(t.Context(), "a", s.Snapshot); err != nil {
		t.Fatal(err)
	}
}

func TestOfflineRevocationRemovesVectors(t *testing.T) {
	f := fixtureIndex(t)
	id := storage.ID()
	f.exec("INSERT INTO devices(id,name,digest) VALUES(?,'tablet',x'03')", id)
	f.add(id, "离线撤权", nil)
	s, err := f.index.Status(t.Context(), id)
	if err != nil {
		t.Fatal(err)
	}
	if stats, err := f.index.Build(t.Context(), id, s.Snapshot); err != nil || !stats.Ready {
		t.Fatal(stats, err)
	}
	if err = f.db.DB.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err = storage.OfflineDevices(f.path, id); err != nil {
		t.Fatal(err)
	}
	f.reopen()
	for _, table := range []string{"memory_vectors", "memory_vector_state"} {
		var n int
		if err = f.db.DB.QueryRow("SELECT count(*) FROM "+table+" WHERE owner=?", id).Scan(&n); err != nil || n != 0 {
			t.Fatal("residual vector", n, err)
		}
	}
}
