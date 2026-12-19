package memory

import (
	"database/sql"
	"os"
	"testing"

	"phoneassistant/internal/benchclock"
)

// Run with -benchtime=1x. Recreate the previous schema from synthetic rows.
// Use full-length device IDs to reflect the space cost of the partition key.
func BenchmarkIndexUpgrade(b *testing.B) {
	b.StopTimer()
	m := benchmarkStore(b, 10000)
	db := m.DB
	if _, err := db.Exec(`
        INSERT INTO devices(id,name,digest)
            VALUES(printf('%032x',1),'phone',x'03'),(printf('%032x',2),'other',x'04');
        UPDATE memories SET owner=printf('%032x',CASE owner WHEN 'phone' THEN 1 ELSE 2 END);`); err != nil {
		b.Fatal(err)
	}
	var path string
	if err := db.QueryRow("SELECT file FROM pragma_database_list WHERE name='main'").Scan(&path); err != nil {
		b.Fatal(err)
	}
	now := benchclock.New()
	var reopen float64
	for range b.N {
		if _, err := db.Exec(`
            DROP INDEX memory_chronology;
            DROP INDEX memory_postings;
            ALTER TABLE memories DROP COLUMN local_only;
            ALTER TABLE memory_terms RENAME TO staging_terms;
            ` + legacyIndex + `
            INSERT INTO memory_terms(term,id) SELECT term,id FROM staging_terms;
            DROP TABLE staging_terms;
            VACUUM;
            PRAGMA wal_checkpoint(TRUNCATE);
            PRAGMA shrink_memory;`); err != nil {
			b.Fatal(err)
		}
		reportStorage(b, db, path, "before")
		b.StartTimer()
		_, err := Open(db)
		b.StopTimer()
		if err != nil {
			b.Fatal(err)
		}
		reportStorage(b, db, path, "after")
		start := now()
		_, err = Open(db)
		reopen += now() - start
		if err != nil {
			b.Fatal(err)
		}
	}
	b.ReportMetric(reopen/float64(b.N), "reopen-us")
}

func reportStorage(b *testing.B, db *sql.DB, path, stage string) {
	b.Helper()
	var live, count int64
	if err := db.QueryRow(`SELECT (page_count-freelist_count)*page_size,
        (SELECT COUNT(*) FROM memory_terms)
        FROM pragma_page_count,pragma_freelist_count,pragma_page_size`).Scan(&live, &count); err != nil {
		b.Fatal(err)
	}
	var disk int64
	for _, name := range []string{path, path + "-wal"} {
		stat, err := os.Stat(name)
		if err != nil && !os.IsNotExist(err) {
			b.Fatal(err)
		}
		if err == nil {
			disk += stat.Size()
		}
	}
	b.ReportMetric(float64(live)/(1<<20), stage+"-active-MiB")
	b.ReportMetric(float64(disk)/(1<<20), stage+"-disk-MiB")
	b.ReportMetric(float64(count), stage+"-terms")
}
