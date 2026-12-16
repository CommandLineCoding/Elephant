package routes

import (
	"context"
	"net/http"
	"testing"

	"github.com/commandlinecoding/elephant/server/config"
)

func identityKeyOf(t *testing.T, uid string, number int) string {
	t.Helper()
	var key string
	if err := config.DB.QueryRow(context.Background(),
		`SELECT identity_key FROM user_devices WHERE user_id = $1::uuid AND device_number = $2`, uid, number).Scan(&key); err != nil {
		t.Fatal(err)
	}
	return key
}

func upload(t *testing.T, token, device, key string) int {
	t.Helper()
	body := map[string]interface{}{"identity_key": key, "signed_prekey": "spk", "signature": "sig"}
	if device != "" {
		body["device_id"] = device
	}
	code, _ := callJSON(t, "POST", "/api/e2ee/keys", token, body)
	return code
}

func TestADeviceCannotUploadKeysForAnotherDevice(t *testing.T) {
	a := twoDevices(t)
	first, second := identityKeyOf(t, a.uid, 1), identityKeyOf(t, a.uid, 2)

	if code := upload(t, a.tablet.AccessToken, "main", "stolen"); code != http.StatusForbidden {
		t.Errorf("the second device uploading the first's keys: %d, want 403", code)
	}
	if code := upload(t, a.phone.AccessToken, "d2", "stolen"); code != http.StatusForbidden {
		t.Errorf("the first device uploading the second's keys: %d, want 403", code)
	}
	if identityKeyOf(t, a.uid, 1) != first || identityKeyOf(t, a.uid, 2) != second {
		t.Error("a device's keys were overwritten by another device")
	}
}

func TestADeviceCannotCreateADeviceByUploadingUnderANewId(t *testing.T) {
	a := twoDevices(t)
	for _, id := range []string{"phone-3", "d3", "main2"} {
		if code := upload(t, a.phone.AccessToken, id, "k"); code != http.StatusForbidden {
			t.Errorf("device id %q: %d, want 403", id, code)
		}
	}
	if rows := listDevices(t, a.phone.AccessToken); len(rows) != 2 {
		t.Errorf("a device was created: %+v", rows)
	}
}

func TestAnEmptyDeviceIdMeansThisDevice(t *testing.T) {
	a := twoDevices(t)

	if code := upload(t, a.tablet.AccessToken, "", "second-new"); code != http.StatusOK {
		t.Fatalf("second device, no id: %d", code)
	}
	if code := upload(t, a.phone.AccessToken, "", "first-new"); code != http.StatusOK {
		t.Fatalf("first device, no id: %d", code)
	}
	if got := identityKeyOf(t, a.uid, 2); got != "second-new" {
		t.Errorf("the second device's key = %q", got)
	}
	if got := identityKeyOf(t, a.uid, 1); got != "first-new" {
		t.Errorf("the first device's key = %q", got)
	}
}

func TestATokenFromBeforeSessionsIsTheFirstDevice(t *testing.T) {
	a := twoDevices(t)
	old := legacyAccessToken(t, a.uid)

	if code := upload(t, old, "main", "legacy"); code != http.StatusOK {
		t.Errorf("uploading main: %d", code)
	}
	if code := upload(t, old, "d2", "legacy"); code != http.StatusForbidden {
		t.Errorf("uploading d2: %d, want 403", code)
	}
}

func TestADeviceCannotSetAnotherDevicesFeatures(t *testing.T) {
	a := twoDevices(t)
	set := func(token, device string) int {
		body := map[string]interface{}{"features": []string{"group_e2ee"}}
		if device != "" {
			body["device_id"] = device
		}
		code, _ := callJSON(t, "PUT", "/api/e2ee/features", token, body)
		return code
	}

	if code := set(a.tablet.AccessToken, "main"); code != http.StatusForbidden {
		t.Errorf("the second device setting the first's features: %d, want 403", code)
	}
	if code := set(a.tablet.AccessToken, ""); code != http.StatusOK {
		t.Errorf("the second device setting its own: %d", code)
	}
	if code := set(a.tablet.AccessToken, "d2"); code != http.StatusOK {
		t.Errorf("the second device setting its own by id: %d", code)
	}
}
