package memory

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"phoneassistant/internal/retrieval"
)

// Exact search bounds memory and request time on a desktop without a
// second database. Never represent a truncated corpus as complete.
const (
	IndexLimit = 4096
	BuildLimit = 64
)

var (
	ErrIndexFull = errors.New("memory index exceeds capacity")
	ErrBuilding  = errors.New("another memory indexing request is in progress")
)

// Store only a versioned, normalized vector and its source coordinates.
// An edit, including local-only/profile changes from an older client,
// invalidates its vectors even if the serving runtime is no longer enabled.
func initVectorIndex(tx *sql.Tx) error {
	_, err := tx.Exec(`
	CREATE TABLE IF NOT EXISTS memory_vector_state(
		owner TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
		epoch TEXT NOT NULL, model TEXT NOT NULL, revision TEXT NOT NULL,
		format TEXT NOT NULL, dimension INTEGER NOT NULL);
	CREATE TABLE IF NOT EXISTS memory_vectors(
		owner TEXT NOT NULL REFERENCES memory_vector_state(owner) ON DELETE CASCADE,
		id TEXT NOT NULL REFERENCES memories(id) ON DELETE CASCADE,
		version INTEGER NOT NULL, part INTEGER NOT NULL CHECK(part>=0),
		data BLOB NOT NULL CHECK(length(data) BETWEEN 8 AND 16384),
		PRIMARY KEY(owner,id,part)) WITHOUT ROWID;
	CREATE INDEX IF NOT EXISTS memory_vector_source ON memory_vectors(id);
	CREATE TRIGGER IF NOT EXISTS vector_memory_change AFTER UPDATE ON memories
	WHEN OLD.state='confirmed' OR NEW.state='confirmed'
	BEGIN
		DELETE FROM memory_vectors WHERE id=OLD.id;
		UPDATE memory_vector_state SET epoch=lower(hex(randomblob(16))) WHERE owner=OLD.owner OR owner=NEW.owner;
	END;
	CREATE TRIGGER IF NOT EXISTS vector_memory_insert AFTER INSERT ON memories
	WHEN NEW.state='confirmed'
	BEGIN
		UPDATE memory_vector_state SET epoch=lower(hex(randomblob(16))) WHERE owner=NEW.owner;
	END;
	CREATE TRIGGER IF NOT EXISTS vector_memory_delete AFTER DELETE ON memories
	WHEN OLD.state='confirmed'
	BEGIN
		UPDATE memory_vector_state SET epoch=lower(hex(randomblob(16))) WHERE owner=OLD.owner;
	END;
	CREATE TRIGGER IF NOT EXISTS vector_revoke AFTER UPDATE OF revoked ON devices
	WHEN NEW.revoked!=0
	BEGIN
		DELETE FROM memory_vectors WHERE owner=NEW.id;
		DELETE FROM memory_vector_state WHERE owner=NEW.id;
	END;`)
	return err
}

type IndexStatus struct {
	retrieval.Models
	Enabled    bool   `json:"enabled"`
	Snapshot   string `json:"snapshot"`
	Corpus     string `json:"corpus"`
	Eligible   int    `json:"eligible"`
	Passages   int    `json:"passages"`
	Indexed    int    `json:"indexed"`
	Stored     int    `json:"stored"`
	Ready      bool   `json:"ready"`
	CanLookup  bool   `json:"can_lookup,omitempty"`
	Overflow   bool   `json:"overflow"`
	Capacity   int    `json:"capacity"`
	BuildLimit int    `json:"build_limit"`
}

type VectorIndex struct {
	db       *sql.DB
	encoder  retrieval.Encoder
	building chan struct{}
}

func NewVectorIndex(db *sql.DB, encoder retrieval.Encoder) *VectorIndex {
	return &VectorIndex{db: db, encoder: encoder, building: make(chan struct{}, 1)}
}

func (i *VectorIndex) Models() retrieval.Models {
	if i == nil || i.encoder == nil {
		return retrieval.Models{}
	}
	return i.encoder.ModelsForIndex()
}

type snapshot struct {
	IndexStatus
	owner, epoch, model, revision, format string
	dimension                             int
	expires                               int64
	passages                              []retrieval.Passage
	sources                               map[string]sourceVersion
}
type sourceVersion struct{ Version, Start, Count int }

const activeIndex = `SELECT coalesce(s.epoch,''),coalesce(s.model,''),coalesce(s.revision,''),
	coalesce(s.format,''),coalesce(s.dimension,0)
	FROM devices d LEFT JOIN memory_vector_state s ON d.id=s.owner
	WHERE d.id=? AND d.revoked=0`

func (i *VectorIndex) read(ctx context.Context, owner string) (*snapshot, error) {
	tx, err := i.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	s := &snapshot{owner: owner, sources: make(map[string]sourceVersion)}
	s.Capacity = IndexLimit
	s.BuildLimit = BuildLimit
	s.Models = i.Models()
	s.Enabled = s.Vector != ""
	if err = tx.QueryRowContext(ctx, activeIndex, owner).Scan(&s.epoch, &s.model, &s.revision, &s.format, &s.dimension); err != nil {
		return nil, err
	}
	if err = s.readPassages(ctx, tx); err != nil {
		return nil, err
	}
	if err = s.readVectors(ctx, tx); err != nil {
		return nil, err
	}
	if err = s.prune(ctx, tx); err != nil {
		return nil, err
	}
	if err = tx.Commit(); err != nil {
		return nil, err
	}
	s.Ready = s.Enabled && !s.Overflow && s.Passages > 0 && s.Indexed == s.Passages
	s.CanLookup = s.Ready
	// Bind both one-turn retrieval and build/clear to the paired owner,
	// selected models, eligible source versions and current index generation.
	// A client may continue a short series of builds only if the sources
	// and model names it showed the user have not changed. This stable
	// fingerprint never authorizes a request by itself.
	key := sha256.New()
	fmt.Fprintf(key, "%q %q %q %q %d %d %t\n", owner, retrieval.Format, s.Vector, s.Reranker, s.Eligible, s.Passages, s.Overflow)
	for _, p := range s.passages {
		if p.Part == 0 {
			fmt.Fprintf(key, "%q %d\n", p.Source, s.sources[p.Source].Version)
		}
	}
	s.Corpus = hex.EncodeToString(key.Sum(nil))
	fmt.Fprintf(key, "%q %d %d\n", s.epoch, s.Indexed, s.Stored)
	s.Snapshot = hex.EncodeToString(key.Sum(nil))
	return s, nil
}

func (s *snapshot) readPassages(ctx context.Context, tx *sql.Tx) error {
	// Use external eligibility even if both configured models are local.
	// Tags stay inside the lexical ranker and never enter embedding inputs.
	rows, err := tx.QueryContext(ctx, `SELECT m.id,m.version,m.body,m.priority,m.expires,
		json_extract(m.profile,'$.tags')
		FROM memories m WHERE m.owner=?1 AND `+eligibleSQL+`
		ORDER BY m.updated DESC,m.rowid DESC LIMIT ?2`, s.owner, IndexLimit+1, false)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var id, body string
		var tags sql.NullString
		var version, priority int
		var expires int64
		if err = rows.Scan(&id, &version, &body, &priority, &expires, &tags); err != nil {
			return err
		}
		if Sensitive(body) {
			continue
		}
		s.Eligible++
		if expires > 0 && (s.expires == 0 || expires < s.expires) {
			s.expires = expires
		}
		chunks := retrieval.Split(id, body)
		s.Passages += len(chunks)
		if s.Passages > IndexLimit {
			s.Overflow = true
			break
		}
		var labels []string
		if tags.Valid {
			if err = json.Unmarshal([]byte(tags.String), &labels); err != nil {
				return err
			}
		}
		s.sources[id] = sourceVersion{version, len(s.passages), len(chunks)}
		hints := strings.Join(labels, " ")
		for _, p := range chunks {
			p.Labels = hints
			p.Priority = priority
			s.passages = append(s.passages, p)
		}
	}
	return rows.Err()
}

func (s *snapshot) sameSpace(rev string) bool {
	return s.Enabled && s.model == s.Vector && s.format == retrieval.Format && rev != "" &&
		s.revision == rev && s.dimension >= 2 && s.dimension <= retrieval.MaxDimensions
}

func (s *snapshot) readVectors(ctx context.Context, tx *sql.Tx) error {
	if s.epoch == "" {
		return nil
	}
	if s.Overflow || !s.sameSpace(s.revision) {
		return tx.QueryRowContext(ctx, "SELECT count(*) FROM memory_vectors WHERE owner=?", s.owner).Scan(&s.Stored)
	}
	rows, err := tx.QueryContext(ctx, "SELECT id,version,part,data FROM memory_vectors WHERE owner=?", s.owner)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		var version, part int
		var data []byte
		if err = rows.Scan(&id, &version, &part, &data); err != nil {
			return err
		}
		s.Stored++
		source, ok := s.sources[id]
		if !ok || source.Version != version || part < 0 || part >= source.Count || len(data) != s.dimension*4 {
			continue
		}
		if _, err := retrieval.Similarity(data, data); err != nil {
			continue
		}
		s.passages[source.Start+part].Vector = data
		s.Indexed++
	}
	return rows.Err()
}

// Expiration advances even without a write. All other eligibility changes
// advance the epoch via triggers. Before the very first build there may be
// no epoch yet, so check the individual inputs in the same SQL snapshot.
type queryContext interface {
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

func (s *snapshot) valid(ctx context.Context, q queryContext, batch []retrieval.Passage) bool {
	if ctx.Err() != nil || s.expired() {
		return false
	}
	if s.epoch != "" {
		var valid bool
		err := q.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM devices d JOIN memory_vector_state s ON d.id=s.owner
			WHERE d.id=? AND d.revoked=0 AND s.epoch=?)`, s.owner, s.epoch).Scan(&valid)
		return err == nil && valid && ctx.Err() == nil && !s.expired()
	}
	{
		if len(batch) == 0 {
			return false
		}
		required := make(map[string]int)
		for _, p := range batch {
			required[p.Source] = s.sources[p.Source].Version
		}
		input, err := json.Marshal(required)
		if err != nil {
			return false
		}
		var count int
		if err = q.QueryRowContext(ctx, `SELECT count(*) FROM json_each(?2) v CROSS JOIN memories m
			ON m.id=v.key AND m.version=v.value WHERE m.owner=?1 AND EXISTS(SELECT 1 FROM devices WHERE id=?1 AND revoked=0)
			AND NOT EXISTS(SELECT 1 FROM memory_vector_state WHERE owner=?1) AND `+eligibleSQL, s.owner, string(input), false).Scan(&count); err != nil || count != len(required) {
			return false
		}
	}
	return ctx.Err() == nil && !s.expired()
}

func (s *snapshot) expired() bool { return s.expires > 0 && s.expires <= time.Now().UnixMilli() }
