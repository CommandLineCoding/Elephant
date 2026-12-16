package repository

import (
	"context"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
)

func countRows(t *testing.T, query string, args ...any) int {
	t.Helper()
	var n int
	if err := config.DB.QueryRow(context.Background(), query, args...).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestResettingOneDevicesKeysLeavesTheOthers(t *testing.T) {
	alice, bob := contactTestUser(t, "rk-a"), contactTestUser(t, "rk-b")
	uploadDevice(t, alice, MainDevice, "k1")
	uploadDevice(t, alice, "tablet", "k2")
	id := sendMsg(t, bob, alice, "hi", time.Now())
	for _, device := range []int{1, 2} {
		if _, err := config.DB.Exec(context.Background(), `
			INSERT INTO message_copies (message_id, target_user, target_device, content)
			VALUES ($1::uuid, $2::uuid, $3, 'c')`, id, alice, device); err != nil {
			t.Fatal(err)
		}
	}

	if err := NewE2EERepository().ResetUserKeys(context.Background(), alice, 2); err != nil {
		t.Fatal(err)
	}

	if _, found := deviceNumber(t, alice, "tablet"); found {
		t.Error("the reset device's keys are still there")
	}
	if _, found := deviceNumber(t, alice, MainDevice); !found {
		t.Error("another device's keys were wiped")
	}
	if n := countRows(t, `SELECT count(*) FROM message_copies WHERE target_user = $1::uuid AND target_device = 2`, alice); n != 0 {
		t.Errorf("%d copies for the reset device were left", n)
	}
	if n := countRows(t, `SELECT count(*) FROM message_copies WHERE target_user = $1::uuid AND target_device = 1`, alice); n != 1 {
		t.Errorf("the other device's copy count = %d, want 1", n)
	}
}

func TestResettingKeysOfTheOnlyDeviceWorksAsBefore(t *testing.T) {
	uid := contactTestUser(t, "rk-only")
	uploadDevice(t, uid, MainDevice, "k1")

	if err := NewE2EERepository().ResetUserKeys(context.Background(), uid, 1); err != nil {
		t.Fatal(err)
	}
	if _, found := deviceNumber(t, uid, MainDevice); found {
		t.Error("the keys are still there")
	}
}

func TestASessionSaysWhichDeviceItBelongsTo(t *testing.T) {
	ctx := context.Background()
	uid := contactTestUser(t, "sess-dev")
	repo := NewRefreshTokenRepository()
	const session = "11111111-2222-3333-4444-555555555555"
	if err := repo.StoreSessionToken(ctx, uid, session, "Tablet", "hash-sess-dev", time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}

	if active, device, err := repo.ActiveSession(ctx, uid, session); err != nil || !active || device != 1 {
		t.Errorf("a new session: active=%v device=%d err=%v, want active on device 1", active, device, err)
	}
	if _, err := config.DB.Exec(ctx, `UPDATE refresh_tokens SET device_number = 3 WHERE session_id = $1::uuid`, session); err != nil {
		t.Fatal(err)
	}
	if active, device, _ := repo.ActiveSession(ctx, uid, session); !active || device != 3 {
		t.Errorf("after binding: active=%v device=%d, want active on device 3", active, device)
	}
	if d, _ := repo.SessionDevice(ctx, uid, session); d != 3 {
		t.Errorf("SessionDevice = %d, want 3", d)
	}

	// Someone else's, a missing one and a token from before sessions are device 1.
	other := contactTestUser(t, "sess-other")
	if active, device, _ := repo.ActiveSession(ctx, other, session); active || device != 1 {
		t.Errorf("another user's session: active=%v device=%d", active, device)
	}
	if active, device, _ := repo.ActiveSession(ctx, uid, ""); active || device != 1 {
		t.Errorf("no session: active=%v device=%d", active, device)
	}
}
