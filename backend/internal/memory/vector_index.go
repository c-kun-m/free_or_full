package memory

import (
	"context"
	"database/sql"
	"strings"
	"time"

	"phoneassistant/internal/retrieval"
	"phoneassistant/internal/storage"
)

func (i *VectorIndex) Status(ctx context.Context, owner string) (IndexStatus, error) {
	s, err := i.read(ctx, owner)
	if err != nil {
		return IndexStatus{}, err
	}
	return s.IndexStatus, nil
}

func (i *VectorIndex) checked(ctx context.Context, owner, token string) (*snapshot, error) {
	if len(token) != 64 {
		return nil, Invalid
	}
	s, err := i.read(ctx, owner)
	if err != nil {
		return nil, err
	}
	if s.Snapshot != token || s.expired() {
		return nil, Conflict
	}
	return s, nil
}

// Browsing, paging and the final explicit selection must all see exactly
// the same authorized, complete index. Never resolve a partial selection.
func (i *VectorIndex) checkedLookup(ctx context.Context, owner, token string) (*snapshot, error) {
	s, err := i.checked(ctx, owner, token)
	if err != nil {
		return nil, err
	}
	if !s.CanLookup || s.epoch == "" || !s.sameSpace(s.revision) {
		return nil, Conflict
	}
	return s, nil
}

// Build is one user-initiated, bounded operation. No periodic model calls,
// no network waits while holding the SQLite connection, and no partial write
// when a batch is cancelled, a source changes or the model is replaced.
func (i *VectorIndex) Build(ctx context.Context, owner, token string) (IndexStatus, error) {
	var empty IndexStatus
	select {
	case i.building <- struct{}{}:
		defer func() { <-i.building }()
	default:
		return empty, ErrBuilding
	}
	// Leave the mobile transport (20s) room to return a useful timeout.
	ctx, cancel := context.WithTimeout(ctx, 16*time.Second)
	defer cancel()
	s, err := i.checked(ctx, owner, token)
	if err != nil {
		return empty, err
	}
	if !s.Enabled {
		return empty, retrieval.ErrUnavailable
	}
	if s.Overflow {
		return empty, ErrIndexFull
	}
	if s.Passages == 0 {
		return s.IndexStatus, nil
	}
	rev, err := i.encoder.Revision(ctx)
	if err != nil || rev == "" {
		return empty, retrieval.ErrUnavailable
	}
	same := s.sameSpace(rev)
	var pending []retrieval.Passage
	for _, p := range s.passages {
		if same && len(p.Vector) > 0 {
			continue
		}
		pending = append(pending, p)
		if len(pending) == BuildLimit {
			break
		}
	}
	if len(pending) == 0 {
		return s.IndexStatus, nil
	}
	size := 0
	for start := 0; start < len(pending); {
		n := min(retrieval.MaxBatch, len(pending)-start)
		batch := pending[start : start+n]
		texts := make([]string, n)
		for j, p := range batch {
			texts[j] = retrieval.DocumentInput(s.Vector, p)
		}
		data, err := retrieval.EncodeBatch(ctx, i.encoder, rev, texts, func() bool { return s.valid(ctx, i.db, batch) })
		if err != nil {
			return empty, err
		}
		for j, v := range data {
			if size != 0 && size != len(v) || same && s.dimension*4 != len(v) {
				return empty, retrieval.ErrVector
			}
			size = len(v)
			batch[j].Vector = v
		}
		start += n
	}
	if err = i.commit(ctx, s, rev, size/4, pending); err != nil {
		return empty, err
	}
	return i.Status(ctx, owner)
}

func (i *VectorIndex) commit(ctx context.Context, s *snapshot, rev string, dim int, batch []retrieval.Passage) error {
	tx, err := i.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if !s.valid(ctx, tx, batch) {
		return Conflict
	}
	if !s.sameSpace(rev) {
		if _, err = tx.ExecContext(ctx, "DELETE FROM memory_vector_state WHERE owner=?", s.owner); err != nil {
			return err
		}
	}
	if _, err = tx.ExecContext(ctx, `INSERT INTO memory_vector_state(owner,epoch,model,revision,format,dimension)
		VALUES(?,?,?,?,?,?) ON CONFLICT(owner) DO UPDATE SET epoch=excluded.epoch`,
		s.owner, storage.ID(), s.Vector, rev, retrieval.Format, dim); err != nil {
		return err
	}
	stmt, err := tx.PrepareContext(ctx, `INSERT OR REPLACE INTO memory_vectors(owner,id,version,part,data) VALUES(?,?,?,?,?)`)
	if err != nil {
		return err
	}
	defer stmt.Close()
	for _, p := range batch {
		if _, err = stmt.ExecContext(ctx, s.owner, p.Source, s.sources[p.Source].Version, p.Part, p.Vector); err != nil {
			return err
		}
	}
	if s.expired() {
		return Conflict
	}
	return tx.Commit()
}

// Clear remains available if the operator disables the model. Retain only
// a fresh empty generation, so an in-flight build cannot resurrect vectors.
func (i *VectorIndex) Clear(ctx context.Context, owner, token string) (IndexStatus, error) {
	var empty IndexStatus
	s, err := i.checked(ctx, owner, token)
	if err != nil {
		return empty, err
	}
	tx, err := i.db.BeginTx(ctx, nil)
	if err != nil {
		return empty, err
	}
	defer tx.Rollback()
	var epoch string
	err = tx.QueryRowContext(ctx, `SELECT coalesce(s.epoch,'') FROM devices d LEFT JOIN memory_vector_state s
		ON d.id=s.owner WHERE d.id=? AND d.revoked=0`, owner).Scan(&epoch)
	if err != nil {
		return empty, err
	}
	if s.epoch != epoch {
		return empty, Conflict
	}
	if _, err = tx.ExecContext(ctx, "DELETE FROM memory_vector_state WHERE owner=?", owner); err != nil {
		return empty, err
	}
	if _, err = tx.ExecContext(ctx, `INSERT INTO memory_vector_state VALUES(?,?,'','','',0)`, owner, storage.ID()); err != nil {
		return empty, err
	}
	if err = tx.Commit(); err != nil {
		return empty, err
	}
	return i.Status(ctx, owner)
}

type Evidence struct {
	NoCandidates bool
	Sources      []storage.RecallSource
	Facts        []string
	Dense        bool
	Paired       bool
	Allowed      func() bool
}

// Lookup is a read-only, human-facing search. It cannot create a chat,
// disclose a history or invoke a generator. There is no persisted query.
type Lookup struct {
	Snapshot  string     `json:"snapshot"`
	Semantic  bool       `json:"semantic"`
	Excerpts  []string   `json:"excerpts"`
	Choices   []string   `json:"choices,omitempty"`
	Positions []Position `json:"positions,omitempty"`
}

func (i *VectorIndex) Lookup(ctx context.Context, owner, token, question string) (Lookup, error) {
	if !retrieval.ValidQuery(question) || Sensitive(question) {
		return Lookup{}, Invalid
	}
	s, err := i.checkedLookup(ctx, owner, token)
	if err != nil {
		return Lookup{}, err
	}
	allowed := func() bool { return s.valid(ctx, i.db, nil) }
	res, err := retrieval.Browse(ctx, retrieval.Request{
		Query: strings.TrimSpace(question), Passages: s.passages, Revision: s.revision,
		Model: i.encoder, Allowed: allowed, Limit: 4,
	})
	if err != nil {
		return Lookup{}, err
	}
	out := Lookup{Snapshot: s.Snapshot, Semantic: res.Dense, Excerpts: make([]string, 0, len(res.Hits))}
	key := selectionKey(s.Snapshot, question)
	canPage := false
	for _, h := range res.Hits {
		p := s.passages[h.Index]
		out.Excerpts = append(out.Excerpts, p.Text)
		out.Choices = append(out.Choices, key.choice(p))
		count := s.sources[p.Source].Count
		out.Positions = append(out.Positions, Position{Part: p.Part, Count: count})
		canPage = canPage || count > 1
	}
	if !canPage {
		out.Positions = nil
	}
	if !allowed() {
		return Lookup{}, Conflict
	}
	return out, nil
}

func (i *VectorIndex) Search(ctx context.Context, owner, token, question string, accept func(string) bool) (Evidence, error) {
	s, err := i.checked(ctx, owner, token)
	if err != nil {
		return Evidence{}, err
	}
	if s.Enabled && !s.Overflow && s.Passages == 0 {
		return Evidence{NoCandidates: true}, nil
	}
	if !s.Ready || s.epoch == "" || !s.sameSpace(s.revision) {
		return Evidence{}, Conflict
	}
	// Do not keep the vectors and full notes alive while the answer streams.
	allowed := s.guard(ctx, i.db)
	passages := s.passages
	r := retrieval.Request{Accept: accept, Query: question, Passages: passages, Revision: s.revision, Model: i.encoder,
		Allowed: allowed, Limit: 4, OnePerSource: true, Personal: true}
	if Sensitive(question) {
		return Evidence{}, Invalid
	}
	result, err := retrieval.Search(ctx, r)
	if err != nil {
		return Evidence{}, err
	}
	if !allowed() {
		return Evidence{}, Conflict
	}
	answer := Evidence{NoCandidates: len(passages) == 0, Allowed: allowed, Dense: result.Dense, Paired: result.Paired}
	for _, h := range result.Hits {
		p := passages[h.Index]
		answer.Facts = append(answer.Facts, p.Text)
		answer.Sources = append(answer.Sources, storage.RecallSource{ID: p.Source, Version: s.sources[p.Source].Version, Part: p.Part})
	}
	return answer, nil
}

// Remove residual data for inaccessible sources (including expired or
// contested claims) when a stale index is observed. Eligibility never depends
// on this cleanup -- readPassages filters them on every request.
func (s *snapshot) prune(ctx context.Context, tx *sql.Tx) error {
	if s.Stored == 0 || s.Overflow || s.Indexed == s.Stored {
		return nil
	}
	res, err := tx.ExecContext(ctx, `DELETE FROM memory_vectors WHERE owner=?1 AND id NOT IN (
	SELECT m.id FROM memories m WHERE m.owner=?1 AND m.state=?2 AND `+eligibleSQL+`)`, s.owner, "confirmed", false)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	s.Stored -= int(n)
	return nil
}

// Sources opens only the recorded coordinates in the same live snapshot.
// No model work, retrieval rerun or trust in client-supplied memory IDs.
func (i *VectorIndex) Sources(ctx context.Context, owner, token string, refs []storage.RecallSource) ([]string, error) {
	if len(refs) == 0 || len(refs) > 4 {
		return nil, Invalid
	}
	s, err := i.checked(ctx, owner, token)
	if err != nil {
		return nil, err
	}
	if !s.Ready {
		return nil, Conflict
	}
	out := make([]string, 0, len(refs))
	for _, ref := range refs {
		doc, ok := s.sources[ref.ID]
		if !ok || doc.Version != ref.Version || ref.Part < 0 || ref.Part >= doc.Count {
			return nil, Conflict
		}
		out = append(out, s.passages[doc.Start+ref.Part].Text)
	}
	if !s.valid(ctx, i.db, nil) {
		return nil, Conflict
	}
	return out, nil
}
