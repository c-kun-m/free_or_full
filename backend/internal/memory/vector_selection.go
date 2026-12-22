package memory

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"strconv"
	"strings"

	"phoneassistant/internal/retrieval"
	"phoneassistant/internal/storage"
)

// Choices are opaque locators, not credentials. Authorization always comes
// from the authenticated device and a fresh read of the eligible snapshot.
// No raw query or list of passages needs to be retained between requests.
type choiceKey [sha256.Size]byte

func selectionKey(token, question string) choiceKey {
	return sha256.Sum256([]byte("memory-choice-v1\x00" + token + "\x00" + strings.TrimSpace(question)))
}

func (key choiceKey) choice(p retrieval.Passage) string {
	h := sha256.New()
	h.Write(key[:])
	h.Write([]byte(p.Source + "\x00" + strconv.Itoa(p.Part) + "\x00"))
	h.Write([]byte(p.Text))
	return hex.EncodeToString(h.Sum(nil))
}

func ValidSelection(choices []string, question string) bool {
	if len(choices) < 1 || len(choices) > 4 || !retrieval.ValidQuery(strings.TrimSpace(question)) || Sensitive(question) {
		return false
	}
	seen := map[string]bool{}
	for _, choice := range choices {
		if len(choice) != 2*sha256.Size || seen[choice] || strings.Trim(choice, "abcdef0123456789") != "" {
			return false
		}
		seen[choice] = true
	}
	return true
}

func (s *snapshot) guard(ctx context.Context, db *sql.DB) func() bool {
	permit := &snapshot{owner: s.owner, epoch: s.epoch, expires: s.expires}
	return func() bool { return permit.valid(ctx, db, nil) }
}

// Selected cannot fall through to automatic retrieval. Resolve every choice
// against the same question and current source versions, or disclose nothing.
// No encoding, ranking, model retry, or second copy of the text in chat state.
func (i *VectorIndex) Selected(ctx context.Context, owner, token, question string, choices []string) (Evidence, error) {
	if !ValidSelection(choices, question) {
		return Evidence{}, Invalid
	}
	s, err := i.checked(ctx, owner, token)
	if err != nil {
		return Evidence{}, err
	}
	if !s.CanLookup || s.epoch == "" || !s.sameSpace(s.revision) {
		return Evidence{}, Conflict
	}
	positions := make(map[string]int, len(choices))
	for index, id := range choices {
		positions[id] = index
	}
	out := Evidence{
		Facts: make([]string, len(choices)), Sources: make([]storage.RecallSource, len(choices)),
		Allowed: s.guard(ctx, i.db),
	}
	seen := map[string]bool{}
	key := selectionKey(token, question)
	for j, p := range s.passages {
		if j%64 == 0 && ctx.Err() != nil {
			return Evidence{}, ctx.Err()
		}
		id := key.choice(p)
		index, ok := positions[id]
		if !ok {
			continue
		}
		if seen[p.Source] {
			return Evidence{}, Conflict
		}
		out.Facts[index] = p.Text
		out.Sources[index] = storage.RecallSource{ID: p.Source, Version: s.sources[p.Source].Version, Part: p.Part}
		seen[p.Source] = true
		delete(positions, id)
		if len(positions) == 0 {
			break
		}
	}
	if len(positions) > 0 || !out.Allowed() {
		return Evidence{}, Conflict
	}
	return out, nil
}
