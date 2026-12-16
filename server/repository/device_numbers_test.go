package repository

import (
	"context"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
)

// issueDevice hands the account the device number in a device id, as approving
// a device does, so keys can be uploaded for it.
func issueDevice(t *testing.T, uid, device string) {
	t.Helper()
	if n, ok := DeviceNumberOf(device); ok && n > 1 {
		if _, err := config.DB.Exec(context.Background(),
			`UPDATE users SET next_device_number = GREATEST(next_device_number, $2) WHERE id = $1::uuid`, uid, n+1); err != nil {
			t.Fatal(err)
		}
	}
}

func uploadDevice(t *testing.T, uid, device, key string) {
	t.Helper()
	issueDevice(t, uid, device)
	err := NewE2EERepository().SaveDeviceKeys(context.Background(), uid, models.UploadKeysReq{
		DeviceID: device, IdentityKey: key, SignedPrekey: "spk-" + key, Signature: "sig-" + key,
	})
	if err != nil {
		t.Fatal(err)
	}
}

func deviceNumber(t *testing.T, uid, device string) (n int, found bool) {
	t.Helper()
	err := config.DB.QueryRow(context.Background(),
		`SELECT device_number FROM user_devices WHERE user_id = $1::uuid AND device_id = $2`, uid, device).Scan(&n)
	return n, err == nil
}

func TestTheFirstDeviceIsNumberOne(t *testing.T) {
	uid := contactTestUser(t, "dev1")
	uploadDevice(t, uid, MainDevice, "key-a")

	if n, ok := deviceNumber(t, uid, MainDevice); !ok || n != 1 {
		t.Errorf("main device number = %d (found %v), want 1", n, ok)
	}
}

func TestUploadingKeysAgainKeepsTheNumber(t *testing.T) {
	uid := contactTestUser(t, "dev2")
	uploadDevice(t, uid, MainDevice, "key-a")
	uploadDevice(t, uid, "d2", "key-b")
	before, _ := deviceNumber(t, uid, "d2")

	uploadDevice(t, uid, "d2", "key-b2")

	if after, _ := deviceNumber(t, uid, "d2"); after != before {
		t.Errorf("number changed from %d to %d when keys were uploaded again", before, after)
	}

}

func TestADevicesNumberIsInItsId(t *testing.T) {
	uid := contactTestUser(t, "dev3")
	uploadDevice(t, uid, MainDevice, "key-a")
	uploadDevice(t, uid, "d2", "key-b")
	uploadDevice(t, uid, "d3", "key-c")

	for device, want := range map[string]int{MainDevice: 1, "d2": 2, "d3": 3} {
		if n, _ := deviceNumber(t, uid, device); n != want {
			t.Errorf("%s has number %d, want %d", device, n, want)
		}
	}
}

func TestOnlyDeviceIdsMadeFromANumberAreAccepted(t *testing.T) {
	uid := contactTestUser(t, "dev4")
	uploadDevice(t, uid, MainDevice, "key-a")
	issueDevice(t, uid, "d2") // so a spelling of d2 would be accepted if the id weren't checked
	issueDevice(t, uid, "d9")
	for _, id := range []string{"phone-2", "d1", "d0", "d256", "dx", "d02", "d+2", "d 2", "D2", "", "main2", "d-3", "d009"} {
		err := NewE2EERepository().SaveDeviceKeys(context.Background(), uid, models.UploadKeysReq{
			DeviceID: id, IdentityKey: "k", SignedPrekey: "s", Signature: "g"})
		if err != ErrBadDeviceID {
			t.Errorf("device id %q: err = %v, want ErrBadDeviceID", id, err)
		}
	}
}

func TestKeysCannotBeUploadedForANumberThatWasNeverIssued(t *testing.T) {
	ctx := context.Background()
	mine, theirs := contactTestUser(t, "dev5a"), contactTestUser(t, "dev5b")
	uploadDevice(t, mine, MainDevice, "key-a")
	issueDevice(t, mine, "d2") // only this account was given number 2
	req := models.UploadKeysReq{DeviceID: "d2", IdentityKey: "k", SignedPrekey: "s", Signature: "g"}

	if err := NewE2EERepository().SaveDeviceKeys(ctx, mine, req); err != nil {
		t.Errorf("an issued number was refused: %v", err)
	}
	if err := NewE2EERepository().SaveDeviceKeys(ctx, theirs, req); err != ErrBadDeviceID {
		t.Errorf("a number that account was never given: err = %v, want ErrBadDeviceID", err)
	}
	req.DeviceID = "d3"
	if err := NewE2EERepository().SaveDeviceKeys(ctx, mine, req); err != ErrBadDeviceID {
		t.Errorf("the next number, not yet issued: err = %v, want ErrBadDeviceID", err)
	}
	if _, found := deviceNumber(t, theirs, "d2"); found {
		t.Error("a device was created for the account that was never given number 2")
	}
}

func TestTwoDevicesOfOneAccountCannotShareANumber(t *testing.T) {
	uid := contactTestUser(t, "dev6")
	uploadDevice(t, uid, MainDevice, "key-a")
	_, err := config.DB.Exec(context.Background(), `
		INSERT INTO user_devices (user_id, device_id, device_number, identity_key, signed_prekey, signed_prekey_signature)
		VALUES ($1::uuid, 'clash', 1, 'k', 's', 'g')`, uid)
	if err == nil {
		t.Error("a second device with number 1 was accepted")
	}
}

func TestAnAccountHasOnlyOneDeviceWaitingForApproval(t *testing.T) {
	uid := contactTestUser(t, "dev7")
	insert := func() error {
		_, err := config.DB.Exec(context.Background(), `
			INSERT INTO pending_devices (user_id, name, identity_key, signed_prekey, signed_prekey_signature, secret_hash, expires_at)
			VALUES ($1::uuid, 'Pixel', 'k', 's', 'g', 'h', $2)`, uid, time.Now().Add(5*time.Minute))
		return err
	}
	if err := insert(); err != nil {
		t.Fatal(err)
	}
	if err := insert(); err == nil {
		t.Error("a second waiting device was accepted")
	}

	// Once approved it no longer counts, and the account can ask again.
	if _, err := config.DB.Exec(context.Background(),
		`UPDATE pending_devices SET approved_at = NOW() WHERE user_id = $1::uuid`, uid); err != nil {
		t.Fatal(err)
	}
	if err := insert(); err != nil {
		t.Errorf("a new request after an approval failed: %v", err)
	}
}

func TestMessageCopiesGoWithTheMessage(t *testing.T) {
	alice, bob := contactTestUser(t, "dev8a"), contactTestUser(t, "dev8b")
	id := sendMsg(t, alice, bob, "for device 1", time.Now())
	copyFor := func(user string, device int, content string) {
		t.Helper()
		if _, err := config.DB.Exec(context.Background(), `
			INSERT INTO message_copies (message_id, target_user, target_device, content)
			VALUES ($1::uuid, $2::uuid, $3, $4)`, id, user, device, content); err != nil {
			t.Fatal(err)
		}
	}
	copyFor(bob, 2, "for bob's second device")
	copyFor(alice, 2, "for alice's own second device")

	if _, err := config.DB.Exec(context.Background(), `DELETE FROM messages WHERE id = $1::uuid`, id); err != nil {
		t.Fatal(err)
	}
	var left int
	if err := config.DB.QueryRow(context.Background(),
		`SELECT count(*) FROM message_copies WHERE message_id = $1::uuid`, id).Scan(&left); err != nil {
		t.Fatal(err)
	}
	if left != 0 {
		t.Errorf("%d copies were left behind after the message was deleted", left)
	}
}

func TestOnlyOneCopyPerDeviceOfAMessage(t *testing.T) {
	alice, bob := contactTestUser(t, "dev9a"), contactTestUser(t, "dev9b")
	id := sendMsg(t, alice, bob, "hi", time.Now())
	insert := func() error {
		_, err := config.DB.Exec(context.Background(), `
			INSERT INTO message_copies (message_id, target_user, target_device, content)
			VALUES ($1::uuid, $2::uuid, 2, 'c')`, id, bob)
		return err
	}
	if err := insert(); err != nil {
		t.Fatal(err)
	}
	if err := insert(); err == nil {
		t.Error("a second copy for the same device was accepted")
	}
}

func TestFetchBundlesGivesEachDeviceItsOwnKeysAndPrekey(t *testing.T) {
	ctx := context.Background()
	uid := contactTestUser(t, "bun1")
	repo := NewE2EERepository()
	for _, device := range []string{MainDevice, "d2"} {
		issueDevice(t, uid, device)
		err := repo.SaveDeviceKeys(ctx, uid, models.UploadKeysReq{
			DeviceID: device, IdentityKey: "key-" + device, SignedPrekey: "spk-" + device, Signature: "sig-" + device,
			OneTimePrekeys: []models.OneTimeKeyReq{{ID: 7, Content: "otp-" + device}},
		})
		if err != nil {
			t.Fatal(err)
		}
	}

	bundles, err := repo.FetchBundles(ctx, uid)
	if err != nil {
		t.Fatal(err)
	}
	if len(bundles) != 2 {
		t.Fatalf("got %d bundles", len(bundles))
	}
	for i, device := range []string{MainDevice, "d2"} {
		b := bundles[i]
		if b.DeviceID != device || b.DeviceNumber != i+1 || b.IdentityKey != "key-"+device || b.SignedPrekey != "spk-"+device {
			t.Errorf("bundle %d = %+v", i, b)
		}
		if b.OneTimePrekeyBody == nil || *b.OneTimePrekeyBody != "otp-"+device || *b.OneTimePrekeyID != 7 {
			t.Errorf("%s got the wrong one-time prekey", device)
		}
	}
	if n := countRows(t, `SELECT count(*) FROM one_time_prekeys WHERE user_id = $1::uuid`, uid); n != 0 {
		t.Errorf("%d one-time prekeys were not used up", n)
	}
}

func TestFetchBundlesWithOneDeviceOutOfPrekeysStillGivesTheOthers(t *testing.T) {
	ctx := context.Background()
	uid := contactTestUser(t, "bun2")
	repo := NewE2EERepository()
	uploadDevice(t, uid, MainDevice, "k1") // no one-time prekeys
	issueDevice(t, uid, "d2")
	err := repo.SaveDeviceKeys(ctx, uid, models.UploadKeysReq{
		DeviceID: "d2", IdentityKey: "k2", SignedPrekey: "s", Signature: "g",
		OneTimePrekeys: []models.OneTimeKeyReq{{ID: 1, Content: "otp"}},
	})
	if err != nil {
		t.Fatal(err)
	}

	bundles, err := repo.FetchBundles(ctx, uid)
	if err != nil {
		t.Fatal(err)
	}
	if bundles[0].OneTimePrekeyBody != nil {
		t.Error("the device with no prekeys was given one")
	}
	if bundles[1].OneTimePrekeyBody == nil {
		t.Error("the other device's prekey was not given")
	}
}

func TestFetchBundlesOfSomeoneWithNoKeysIsEmpty(t *testing.T) {
	uid := contactTestUser(t, "bun3")
	bundles, err := NewE2EERepository().FetchBundles(context.Background(), uid)
	if err != nil || len(bundles) != 0 {
		t.Errorf("got %v, %v", bundles, err)
	}
}
