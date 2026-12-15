package repository

import (
	"context"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
)

func uploadDevice(t *testing.T, uid, device, key string) {
	t.Helper()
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
	uploadDevice(t, uid, "phone-2", "key-b")
	before, _ := deviceNumber(t, uid, "phone-2")

	uploadDevice(t, uid, "phone-2", "key-b2")

	if after, _ := deviceNumber(t, uid, "phone-2"); after != before {
		t.Errorf("number changed from %d to %d when keys were uploaded again", before, after)
	}

	// Uploading again doesn't use up a number either.
	uploadDevice(t, uid, "phone-3", "key-c")
	if n, _ := deviceNumber(t, uid, "phone-3"); n != 3 {
		t.Errorf("the next new device got number %d, want 3", n)
	}
}

func TestOtherDevicesTakeTheNextNumbers(t *testing.T) {
	uid := contactTestUser(t, "dev3")
	uploadDevice(t, uid, MainDevice, "key-a")
	uploadDevice(t, uid, "phone-2", "key-b")
	uploadDevice(t, uid, "tablet", "key-c")

	for device, want := range map[string]int{MainDevice: 1, "phone-2": 2, "tablet": 3} {
		if n, _ := deviceNumber(t, uid, device); n != want {
			t.Errorf("%s has number %d, want %d", device, n, want)
		}
	}
}

func TestANumberIsNotGivenAgainAfterTheDeviceIsRemoved(t *testing.T) {
	uid := contactTestUser(t, "dev4")
	uploadDevice(t, uid, MainDevice, "key-a")
	uploadDevice(t, uid, "phone-2", "key-b")
	if _, err := config.DB.Exec(context.Background(),
		`DELETE FROM user_devices WHERE user_id = $1::uuid AND device_id = 'phone-2'`, uid); err != nil {
		t.Fatal(err)
	}

	uploadDevice(t, uid, "phone-3", "key-c")

	if n, _ := deviceNumber(t, uid, "phone-3"); n != 3 {
		t.Errorf("new device got number %d, want 3 (2 was used by the removed device)", n)
	}
}

func TestAccountsCountDeviceNumbersSeparately(t *testing.T) {
	a, b := contactTestUser(t, "dev5a"), contactTestUser(t, "dev5b")
	uploadDevice(t, a, MainDevice, "key-a")
	uploadDevice(t, a, "phone-2", "key-a2")
	uploadDevice(t, b, MainDevice, "key-b")
	uploadDevice(t, b, "phone-2", "key-b2")

	for _, uid := range []string{a, b} {
		if n, _ := deviceNumber(t, uid, "phone-2"); n != 2 {
			t.Errorf("second device of %s has number %d, want 2", uid, n)
		}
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
