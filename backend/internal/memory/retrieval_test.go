package memory

import (
	"database/sql"
	"errors"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"

	"phoneassistant/internal/storage"
)

func retrievalDB(t *testing.T) *sql.DB {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "recall.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('phone','phone',x'01'),('second','second',x'02')"); err != nil {
		t.Fatal(err)
	}
	return db.DB
}

func TestLongExcerptContainsHit(t *testing.T) {
	db := retrievalDB(t)
	m, err := Open(db)
	if err != nil {
		t.Fatal(err)
	}
	// Lowercasing the Kelvin sign changes the UTF-8 byte width.
	body := strings.Repeat("K气温记录🍵 ", 90) + "最喜欢西湖龙井和 Matcha"
	if _, err = m.Save("phone", "", Edit{Text: body}); err != nil {
		t.Fatal(err)
	}
	for query, want := range map[string]string{"西湖龙井": "西湖龙井", "龙井怎么泡": "龙井", "MATCHA": "Matcha", "🍵 西湖龙井": "西湖龙井"} {
		facts, err := Recall(db, "phone", query)
		if err != nil || len(facts) != 1 || !utf8.ValidString(facts[0]) || utf8.RuneCountInString(facts[0]) != 300 || !strings.Contains(facts[0], want) {
			t.Fatalf("missing %q in excerpt: %#v, %v", want, facts, err)
		}
	}
}

func TestSingleHanScopeAndEdits(t *testing.T) {
	db := retrievalDB(t)
	m, err := Open(db)
	if err != nil {
		t.Fatal(err)
	}
	tx, err := db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if err = Draft(tx, "phone", "unreviewed", "memory", "未确认的茶", false); err != nil {
		t.Fatal(err)
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if _, err = m.Save("second", "", Edit{Text: "另一台设备的茶"}); err != nil {
		t.Fatal(err)
	}
	item, err := m.Save("phone", "", Edit{Text: "常喝白茶"})
	if err != nil {
		t.Fatal(err)
	}
	for _, query := range []string{"茶", "茶？", "  茶 ", "白茶"} {
		facts, err := Recall(db, "phone", query)
		if err != nil || !slices.Equal(facts, []string{item.Text}) {
			t.Fatalf("%q: %v, %v", query, facts, err)
		}
	}
	if _, err = m.Save("second", item.ID, Edit{Version: 1, Text: "泄露"}); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal(err)
	}
	if _, err = m.Save("phone", item.ID, Edit{Version: 1, Text: "改喝热水"}); err != nil {
		t.Fatal(err)
	}
	for _, query := range []string{"茶", "白茶", "？", " ", "!", "🍵"} {
		facts, err := Recall(db, "phone", query)
		if err != nil || len(facts) != 0 {
			t.Fatalf("%q: %v, %v", query, facts, err)
		}
	}
}

const legacyIndex = `
    CREATE INDEX memory_recent ON memories(owner,updated DESC);
    CREATE TABLE memory_terms(
        term TEXT NOT NULL,id TEXT NOT NULL REFERENCES memories(id) ON DELETE CASCADE,
        PRIMARY KEY(term,id));
    CREATE INDEX memory_postings ON memory_terms(id);`

func legacyDatabase(t *testing.T) *sql.DB {
	t.Helper()
	db := retrievalDB(t)
	_, err := db.Exec(`
    CREATE TABLE memories(
        id TEXT PRIMARY KEY,owner TEXT NOT NULL REFERENCES devices(id),category TEXT NOT NULL,
        body TEXT NOT NULL,state TEXT NOT NULL,version INTEGER NOT NULL,updated TEXT NOT NULL,
        run TEXT UNIQUE);
    ` + legacyIndex + `
    INSERT INTO memories VALUES
        ('id1','phone','memory','Coffee 咖啡','confirmed',3,'2026-12-18',NULL),
        ('id2','second','memory','另一台的咖啡','confirmed',1,'2026-12-18',NULL),
        ('id3','phone','reflection','未确认咖啡','pending',1,'2026-12-18','run1');
    INSERT INTO memory_terms VALUES('coffee','id1'),('咖啡','id1'),('咖啡','id2'),('咖啡','id3');
    `)
	if err != nil {
		t.Fatal(err)
	}
	return db
}

func TestMigrateOldIndexAndReopen(t *testing.T) {
	db := legacyDatabase(t)
	for range 2 {
		m, err := Open(db)
		if err != nil {
			t.Fatal(err)
		}
		var count int
		if err = db.QueryRow("SELECT COUNT(*) FROM memory_terms WHERE owner='phone'").Scan(&count); err != nil || count != 2 {
			t.Fatal(count, err)
		}
		entries, err := m.List("phone", "咖啡")
		if err != nil || len(entries) != 2 || entries[0].Run != "run1" || entries[1].Version != 3 {
			t.Fatal(entries, err)
		}
		entries, err = m.List("phone", "COFFEE")
		if err != nil || len(entries) != 1 || entries[0].ID != "id1" {
			t.Fatal(entries, err)
		}
		for owner, want := range map[string]string{"phone": "Coffee 咖啡", "second": "另一台的咖啡"} {
			facts, err := Recall(db, owner, "咖啡")
			if err != nil || !slices.Equal(facts, []string{want}) {
				t.Fatal(facts, err)
			}
		}
	}
	m, err := Open(db)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = m.Save("phone", "id1", Edit{Version: 3, Text: "改喝红茶"}); err != nil {
		t.Fatal(err)
	}
	if _, err = m.Remove("second", "id2", false); err != nil {
		t.Fatal(err)
	}
	var count int
	if err = db.QueryRow("SELECT COUNT(*) FROM memory_terms WHERE term='咖啡'").Scan(&count); err != nil || count != 0 {
		t.Fatal(count, err)
	}
}

func TestIndexMigrationFailureLeavesOldPostings(t *testing.T) {
	db := legacyDatabase(t)
	// Force a schema conflict after renaming the original posting table.
	if _, err := db.Exec("CREATE TABLE memory_chronology(id INTEGER)"); err != nil {
		t.Fatal(err)
	}
	if _, err := Open(db); err == nil {
		t.Fatal("expected schema conflict")
	}
	var count int
	if err := db.QueryRow("SELECT COUNT(*) FROM memory_terms WHERE term='咖啡'").Scan(&count); err != nil || count != 3 {
		t.Fatal(count, err)
	}
	if _, err := db.Exec("DROP TABLE memory_chronology"); err != nil {
		t.Fatal(err)
	}
	if _, err := Open(db); err != nil {
		t.Fatal(err)
	}
}

func TestLegacyWriterAfterMigration(t *testing.T) {
	db := legacyDatabase(t)
	if _, err := Open(db); err != nil {
		t.Fatal(err)
	}
	// The previous service used two-column INSERTs during creation and edit.
	_, err := db.Exec(`CREATE INDEX IF NOT EXISTS memory_recent ON memories(owner,updated DESC);
	    UPDATE memories SET body='果汁' WHERE owner='phone' AND id='id1';
	    DELETE FROM memory_terms WHERE id='id1';
	    INSERT INTO memory_terms(term,id) VALUES('果汁','id1');`)
	if err != nil {
		t.Fatal(err)
	}
	var result string
	err = db.QueryRow(`SELECT m.body FROM memory_terms t JOIN memories m ON m.id=t.id
	    WHERE m.owner='phone' AND m.state='confirmed' AND t.term='果汁'
	    GROUP BY m.id ORDER BY count(*) DESC,m.updated DESC,m.rowid DESC LIMIT 4`).Scan(&result)
	if err != nil || result != "果汁" {
		t.Fatal(result, err)
	}
	if _, err = Open(db); err != nil {
		t.Fatal(err)
	}
	if facts, err := Recall(db, "phone", "果汁"); err != nil || !slices.Equal(facts, []string{"果汁"}) {
		t.Fatal(facts, err)
	}
	if facts, err := Recall(db, "second", "果汁"); err != nil || len(facts) != 0 {
		t.Fatal(facts, err)
	}
}
