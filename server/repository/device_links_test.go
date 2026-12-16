package repository

import (
	"context"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
)

func askToBeLinked(t *testing.T, secretHash string) string {
	t.Helper()
	id, _, err := NewE2EERepository().CreateLink(context.Background(), LinkRequest{
		Name: "Tab", IdentityKey: "ik", SignedPrekey: "spk", Signature: "sig",
		OneTimePrekeys: []models.OneTimeKeyReq{{ID: 1, Content: "o1"}}, Features: []string{"group_e2ee"},
	}, secretHash)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_, _ = config.DB.Exec(context.Background(), `DELETE FROM pending_devices WHERE id = $1::uuid`, id)
	})
	return id
}

func TestAnApprovedRequestCanBeCollectedAgainAfterTheLoginFailed(t *testing.T) {
	ctx := context.Background()
	uid := contactTestUser(t, "lk1")
	uploadDevice(t, uid, MainDevice, "k")
	repo := NewE2EERepository()
	id := askToBeLinked(t, "hash1")
	if _, err := repo.ApproveLink(ctx, uid, id); err != nil {
		t.Fatal(err)
	}

	state, _, number, _, err := repo.CollectLink(ctx, id, "hash1")
	if err != nil || state != LinkApproved || number != 2 {
		t.Fatalf("first collect: %v %v %d", state, err, number)
	}
	if _, _, _, _, err := repo.CollectLink(ctx, id, "hash1"); err != ErrLinkGone {
		t.Fatalf("collecting twice: %v, want ErrLinkGone", err)
	}

	// The login couldn't be made, so the server gives the device another go.
	if err := repo.UncollectLink(ctx, id); err != nil {
		t.Fatal(err)
	}
	if state, _, number, _, err := repo.CollectLink(ctx, id, "hash1"); err != nil || state != LinkApproved || number != 2 {
		t.Errorf("after uncollecting: %v %v %d", state, err, number)
	}
}

func TestOnlyAsManyDevicesCanWaitAsTheServerAllows(t *testing.T) {
	ctx := context.Background()
	var waiting int
	if err := config.DB.QueryRow(ctx, `SELECT count(*) FROM pending_devices WHERE approved_at IS NULL AND expires_at > NOW()`).Scan(&waiting); err != nil {
		t.Fatal(err)
	}
	fill := maxPendingLinks - 1 - waiting // one place left
	if fill < 0 {
		t.Skip("the test database already has too many waiting requests")
	}
	if _, err := config.DB.Exec(ctx, `
		INSERT INTO pending_devices (name, identity_key, signed_prekey, signed_prekey_signature, secret_hash, expires_at)
		SELECT 'filler', 'k', 's', 'g', 'filler-hash', NOW() + interval '5 minutes' FROM generate_series(1, $1::int)`, fill); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = config.DB.Exec(ctx, `DELETE FROM pending_devices WHERE secret_hash = 'filler-hash'`) })

	id := askToBeLinked(t, "hash-last") // takes the last place
	if id == "" {
		t.Fatal("the last place was refused")
	}
	_, _, err := NewE2EERepository().CreateLink(ctx, LinkRequest{Name: "n", IdentityKey: "k", SignedPrekey: "s", Signature: "g"}, "hash-over")
	if err != ErrTooManyLinks {
		t.Errorf("one over the limit: %v, want ErrTooManyLinks", err)
	}
}

func TestAnApprovedDeviceHasAShortWhileToCollectItsLogin(t *testing.T) {
	ctx := context.Background()
	uid := contactTestUser(t, "lk3")
	uploadDevice(t, uid, MainDevice, "k")
	id := askToBeLinked(t, "hash3")

	if _, err := NewE2EERepository().ApproveLink(ctx, uid, id); err != nil {
		t.Fatal(err)
	}

	var left time.Duration
	var secs float64
	if err := config.DB.QueryRow(ctx, `SELECT extract(epoch FROM expires_at - NOW()) FROM pending_devices WHERE id = $1::uuid`, id).Scan(&secs); err != nil {
		t.Fatal(err)
	}
	left = time.Duration(secs * float64(time.Second))
	if left > approvedWindow+5*time.Second || left < approvedWindow-5*time.Second {
		t.Errorf("an approved device has %v to collect, want about %v", left, approvedWindow)
	}
}

func TestAccountsRunOutOfDeviceNumbersAt255(t *testing.T) {
	ctx := context.Background()
	uid := contactTestUser(t, "lk4")
	uploadDevice(t, uid, MainDevice, "k")
	id := askToBeLinked(t, "hash4")

	if _, err := config.DB.Exec(ctx, `UPDATE users SET next_device_number = 256 WHERE id = $1::uuid`, uid); err != nil {
		t.Fatal(err)
	}
	if _, err := NewE2EERepository().ApproveLink(ctx, uid, id); err != ErrDeviceLimit {
		t.Errorf("past the last number: %v, want ErrDeviceLimit", err)
	}
	if _, err := config.DB.Exec(ctx, `UPDATE users SET next_device_number = 255 WHERE id = $1::uuid`, uid); err != nil {
		t.Fatal(err)
	}
	if n, err := NewE2EERepository().ApproveLink(ctx, uid, id); err != nil || n != 255 {
		t.Errorf("the last number: %d, %v, want 255", n, err)
	}
}

func TestARequestWaitsForApprovalForFiveMinutes(t *testing.T) {
	id, expires, err := NewE2EERepository().CreateLink(context.Background(), LinkRequest{
		Name: "n", IdentityKey: "k", SignedPrekey: "s", Signature: "g"}, "hash-life")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_, _ = config.DB.Exec(context.Background(), `DELETE FROM pending_devices WHERE id = $1::uuid`, id)
	})

	if left := time.Until(expires); left > 5*time.Minute || left < 4*time.Minute+50*time.Second {
		t.Errorf("a request waits %v, want 5 minutes", left)
	}
}
