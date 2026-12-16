package routes

import (
	"encoding/json"
	"net/http"
	"testing"
)

type bundleRow struct {
	UserID            string  `json:"user_id"`
	DeviceID          string  `json:"device_id"`
	DeviceNumber      int     `json:"device_number"`
	IdentityKey       string  `json:"identity_key"`
	OneTimePrekeyBody *string `json:"one_time_prekey_body"`
}

func fetchBundles(t *testing.T, token, userID string) (int, []bundleRow) {
	t.Helper()
	code, resp := callSessions(t, "GET", "/api/e2ee/bundles/"+userID, token)
	if code != http.StatusOK {
		return code, nil
	}
	raw, _ := json.Marshal(resp.Data)
	var data struct {
		Devices []bundleRow `json:"devices"`
	}
	if err := json.Unmarshal(raw, &data); err != nil {
		t.Fatal(err)
	}
	return code, data.Devices
}

func TestBundlesAreListedForEachDevice(t *testing.T) {
	a := twoDevices(t)
	reader := startSession(t, sessionUser(t), "Reader")

	code, bundles := fetchBundles(t, reader.AccessToken, a.uid)
	if code != http.StatusOK || len(bundles) != 2 {
		t.Fatalf("got %d, %+v", code, bundles)
	}
	for i, want := range []struct {
		number int
		device string
	}{{1, "main"}, {2, "tablet"}} {
		b := bundles[i]
		if b.DeviceNumber != want.number || b.DeviceID != want.device || b.UserID != a.uid {
			t.Errorf("bundle %d = %+v", i, b)
		}
		if b.IdentityKey != "key-"+want.device {
			t.Errorf("%s has the identity key %q", want.device, b.IdentityKey)
		}
		if b.OneTimePrekeyBody == nil || *b.OneTimePrekeyBody != "otp-"+want.device {
			t.Errorf("%s was given the one-time prekey %v", want.device, b.OneTimePrekeyBody)
		}
	}

	// Each one-time prekey is handed out once. The bundles still come, without it.
	_, again := fetchBundles(t, reader.AccessToken, a.uid)
	if len(again) != 2 {
		t.Fatalf("second fetch: %+v", again)
	}
	for _, b := range again {
		if b.OneTimePrekeyBody != nil {
			t.Errorf("%s was given a one-time prekey twice", b.DeviceID)
		}
	}
}

func TestBundlesOfSomeoneWithNoKeysAreNotFound(t *testing.T) {
	reader := startSession(t, sessionUser(t), "Reader")
	nokeys := sessionUser(t)

	if code, _ := fetchBundles(t, reader.AccessToken, nokeys); code != http.StatusNotFound {
		t.Errorf("a user with no keys: %d, want 404", code)
	}
	if code, _ := fetchBundles(t, reader.AccessToken, "not-a-uuid"); code != http.StatusNotFound {
		t.Errorf("a malformed ID: %d, want 404", code)
	}
}

func TestBundlesNeedASignedInUser(t *testing.T) {
	a := twoDevices(t)
	if code, _ := fetchBundles(t, "", a.uid); code != http.StatusUnauthorized {
		t.Errorf("without a token: %d", code)
	}
}

// Apps that don't know about several devices read one bundle as an object, so
// that endpoint keeps its shape (with the new device_number added).
func TestTheSingleBundleEndpointKeepsItsShape(t *testing.T) {
	a := twoDevices(t)
	reader := startSession(t, sessionUser(t), "Reader")

	for path, want := range map[string]struct {
		device string
		number int
	}{
		"/api/e2ee/bundle/" + a.uid:                       {"main", 1},
		"/api/e2ee/bundle/" + a.uid + "?device_id=tablet": {"tablet", 2},
	} {
		code, resp := callSessions(t, "GET", path, reader.AccessToken)
		if code != http.StatusOK {
			t.Fatalf("%s: %d", path, code)
		}
		obj, ok := resp.Data.(map[string]interface{})
		if !ok {
			t.Fatalf("%s: data is %T, want an object", path, resp.Data)
		}
		if _, hasList := obj["devices"]; hasList {
			t.Errorf("%s now returns a list", path)
		}
		if obj["device_id"] != want.device || obj["device_number"] != float64(want.number) || obj["identity_key"] != "key-"+want.device {
			t.Errorf("%s: %+v", path, obj)
		}
	}
}
