package repository

import (
	"context"
	"testing"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
)

func uploadWithPrekeys(t *testing.T, uid, key string, prekeys ...string) {
	t.Helper()
	req := models.UploadKeysReq{DeviceID: MainDevice, IdentityKey: key, SignedPrekey: "spk-" + key, Signature: "sig-" + key}
	for i, p := range prekeys {
		req.OneTimePrekeys = append(req.OneTimePrekeys, models.OneTimeKeyReq{ID: i + 1, Content: p})
	}
	if err := NewE2EERepository().SaveDeviceKeys(context.Background(), uid, req); err != nil {
		t.Fatal(err)
	}
}

func storedPrekeys(t *testing.T, uid string) []string {
	t.Helper()
	rows, err := config.DB.Query(context.Background(),
		`SELECT key_content FROM one_time_prekeys WHERE user_id = $1::uuid AND device_id = $2 ORDER BY key_id`, uid, MainDevice)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var c string
		if err := rows.Scan(&c); err != nil {
			t.Fatal(err)
		}
		out = append(out, c)
	}
	return out
}

func TestANewIdentityKeyDropsTheOldOneTimePrekeys(t *testing.T) {
	uid := contactTestUser(t, "otp1")
	uploadWithPrekeys(t, uid, "key-old", "old-1", "old-2", "old-3")

	// The app is reinstalled: a new identity and new prekeys, some with the same ids.
	uploadWithPrekeys(t, uid, "key-new", "new-1", "new-2")

	got := storedPrekeys(t, uid)
	if len(got) != 2 || got[0] != "new-1" || got[1] != "new-2" {
		t.Fatalf("stored prekeys %v, want only the new ones", got)
	}
	bundle, err := NewE2EERepository().FetchBundle(context.Background(), uid, MainDevice)
	if err != nil {
		t.Fatal(err)
	}
	if bundle.OneTimePrekeyBody == nil || (*bundle.OneTimePrekeyBody)[:4] != "new-" {
		t.Fatalf("a contact was handed %v", bundle.OneTimePrekeyBody)
	}
}

func TestTheSameIdentityKeyKeepsItsOneTimePrekeys(t *testing.T) {
	uid := contactTestUser(t, "otp2")
	uploadWithPrekeys(t, uid, "key-a", "first-1", "first-2")

	// A top-up with the same identity adds to what is there.
	req := models.UploadKeysReq{DeviceID: MainDevice, IdentityKey: "key-a", SignedPrekey: "spk-key-a", Signature: "sig-key-a",
		OneTimePrekeys: []models.OneTimeKeyReq{{ID: 3, Content: "more-3"}}}
	if err := NewE2EERepository().SaveDeviceKeys(context.Background(), uid, req); err != nil {
		t.Fatal(err)
	}

	if got := storedPrekeys(t, uid); len(got) != 3 {
		t.Fatalf("stored prekeys %v, want all three", got)
	}
}
