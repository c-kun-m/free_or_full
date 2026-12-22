package storage

import (
	"database/sql"
	"encoding/hex"
	"errors"
	"os"
	"strings"
)

// Records remain available for accounting. A new pairing always gets a new
// ID and cannot read the revoked device's space.
func revoke(db *sql.DB, owner string) error {
	result, err := db.Exec("UPDATE devices SET revoked=1 WHERE id=?", owner)
	if err != nil {
		return err
	}
	n, err := result.RowsAffected()
	if err == nil && n != 1 {
		return sql.ErrNoRows
	}
	return err
}

func (s *Store) Revoke(owner string) error { return revoke(s.DB, owner) }

type Device struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Revoked bool   `json:"revoked"`
}

// OfflineDevices is for the desktop owner. Never bootstrap a new database,
// start a listener, load model credentials, replay work or print any digest.
// Require the same exclusive lock as the service, including for a listing.
func OfflineDevices(path, id string) ([]Device, error) {
	if id != "" {
		b, err := hex.DecodeString(strings.ReplaceAll(id, "-", ""))
		if err != nil || len(b) != 16 || len(id) != 36 || id[8] != '-' || id[13] != '-' || id[18] != '-' || id[23] != '-' || strings.ToLower(id) != id {
			return nil, errors.New("supply an exact device ID from --list-devices")
		}
	}
	if info, err := os.Lstat(path); err != nil || !info.Mode().IsRegular() {
		return nil, errors.New("existing device database required, check --data and --demo")
	}
	db, err := sql.Open("sqlite3", path)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	if _, err = db.Exec("PRAGMA busy_timeout=500; PRAGMA foreign_keys=ON; PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE; COMMIT;"); err != nil {
		return nil, errors.New("cannot lock the database, stop the companion first")
	}
	if id != "" {
		if err = revoke(db, id); err != nil {
			return nil, err
		}
	}
	rows, err := db.Query("SELECT id,name,revoked FROM devices WHERE (?1='' OR id=?1) ORDER BY rowid", id)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Device{}
	for rows.Next() {
		var d Device
		if err = rows.Scan(&d.ID, &d.Name, &d.Revoked); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}
