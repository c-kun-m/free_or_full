package storage

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDeviceManagementNeedsExistingPrivateStoreAndExactID(t *testing.T) {
	path := filepath.Join(t.TempDir(), "devices.db")
	if _, err := OfflineDevices(path, ""); err == nil {
		t.Fatal("created an empty store")
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal(err)
	}
	store, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.DB.Close()
	a, b := ID(), ID()
	if _, err = store.DB.Exec("INSERT INTO devices(id,name,digest) VALUES(?, ?,x'0102'),(?, ?,x'0304')", a, "iPhone", b, "test"); err != nil {
		t.Fatal(err)
	}
	if _, err = OfflineDevices(path, a); err == nil {
		t.Fatal("stole service lock")
	}
	if err = store.DB.Close(); err != nil {
		t.Fatal(err)
	}
	for _, wrong := range []string{a[:8], ID(), "-", "all"} {
		if _, err = OfflineDevices(path, wrong); err == nil {
			t.Fatal("mistargeted", wrong)
		}
	}
	ds, err := OfflineDevices(path, "")
	if err != nil || len(ds) != 2 || ds[0].Revoked || ds[1].Revoked {
		t.Fatal(ds, err)
	}
	doc, _ := json.Marshal(ds)
	if strings.Contains(string(doc), "digest") {
		t.Fatal("revealed digest")
	}
	for range 2 {
		ds, err = OfflineDevices(path, a)
		if err != nil || len(ds) != 1 || !ds[0].Revoked || ds[0].ID != a {
			t.Fatal(ds, err)
		}
	}
	db, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.DB.Close()
	if _, err = db.Authenticate([]byte{1, 2}); err == nil {
		t.Fatal("revoked token works")
	}
	if got, err := db.Authenticate([]byte{3, 4}); got != b || err != nil {
		t.Fatal(got, err)
	}
}
