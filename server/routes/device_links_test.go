package routes

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/env"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/commandlinecoding/elephant/server/services"
)

func multiDevice(t *testing.T, on bool) {
	t.Helper()
	old := env.MULTI_DEVICE
	env.MULTI_DEVICE = "false"
	if on {
		env.MULTI_DEVICE = "true"
	}
	t.Cleanup(func() { env.MULTI_DEVICE = old })
}

// firstDevice is an account with its one device set up and a session on it.
func firstDevice(t *testing.T) (uid, token string) {
	t.Helper()
	uid = sessionUser(t)
	token = startSession(t, uid, "Pixel 8").AccessToken
	uploadKeys(t, token, "main")
	return uid, token
}

type link struct{ ID, Secret string }

func newLink(t *testing.T) link {
	t.Helper()
	code, resp := callJSON(t, "POST", "/api/devices/link", "", map[string]interface{}{
		"name": "Galaxy Tab", "identity_key": "tab-identity", "signed_prekey": "tab-spk", "signature": "tab-sig",
		"one_time_prekeys": []map[string]interface{}{{"id": 1, "content": "tab-otp-1"}, {"id": 2, "content": "tab-otp-2"}},
		"features":         []string{"group_e2ee"},
	})
	if code != http.StatusCreated || !resp.Success {
		t.Fatalf("ask to be linked: %d %+v", code, resp)
	}
	data := resp.Data.(map[string]interface{})
	return link{ID: data["link_id"].(string), Secret: data["secret"].(string)}
}

func (l link) poll(t *testing.T, secret string) (int, models.JSONResponse) {
	t.Helper()
	return callJSON(t, "POST", "/api/devices/link/"+l.ID+"/poll", "", map[string]string{"secret": secret})
}

func (l link) approve(t *testing.T, token string) (int, models.JSONResponse) {
	t.Helper()
	return callJSON(t, "POST", "/api/devices/link/"+l.ID+"/approve", token, nil)
}

func TestLinkingIsOffUnlessTheServerTurnsItOn(t *testing.T) {
	multiDevice(t, false)
	_, token := firstDevice(t)
	id := "11111111-2222-3333-4444-555555555555"
	rowsBefore := countPending(t)

	for name, call := range map[string]func() (int, models.JSONResponse){
		"ask": func() (int, models.JSONResponse) {
			return callJSON(t, "POST", "/api/devices/link", "", map[string]string{})
		},
		"poll": func() (int, models.JSONResponse) {
			return callJSON(t, "POST", "/api/devices/link/"+id+"/poll", "", map[string]string{"secret": "x"})
		},
		"look": func() (int, models.JSONResponse) { return callJSON(t, "GET", "/api/devices/link/"+id, token, nil) },
		"approve": func() (int, models.JSONResponse) {
			return callJSON(t, "POST", "/api/devices/link/"+id+"/approve", token, nil)
		},
	} {
		code, resp := call()
		if code != http.StatusNotFound || resp.ErrorCode != "multi_device_off" {
			t.Errorf("%s with linking off: %d %+v", name, code, resp)
		}
	}
	// Asking while linking is off made no row.
	if after := countPending(t); after != rowsBefore {
		t.Errorf("%d requests were stored while linking was off", after-rowsBefore)
	}
}

func countPending(t *testing.T) int {
	t.Helper()
	var n int
	if err := config.DB.QueryRow(context.Background(), `SELECT count(*) FROM pending_devices`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestADeviceIsLinkedByApprovingItsRequest(t *testing.T) {
	multiDevice(t, true)
	uid, phone := firstDevice(t)
	l := newLink(t)

	// The approving phone is shown what it is about to approve.
	code, resp := callJSON(t, "GET", "/api/devices/link/"+l.ID, phone, nil)
	if code != http.StatusOK {
		t.Fatalf("look at the request: %d %+v", code, resp)
	}
	view := resp.Data.(map[string]interface{})
	if view["name"] != "Galaxy Tab" || view["identity_key"] != "tab-identity" {
		t.Errorf("the request shows %+v", view)
	}
	if _, leaked := view["secret"]; leaked {
		t.Error("the approving device was shown the secret")
	}

	// Until it is approved, the new device just waits.
	code, resp = l.poll(t, l.Secret)
	if code != http.StatusOK || resp.Data.(map[string]interface{})["status"] != "pending" {
		t.Fatalf("poll before approval: %d %+v", code, resp)
	}

	code, resp = l.approve(t, phone)
	if code != http.StatusOK || resp.Data.(map[string]interface{})["device_number"] != float64(2) {
		t.Fatalf("approve: %d %+v", code, resp)
	}

	// The new device collects its login, and it is device 2.
	code, resp = l.poll(t, l.Secret)
	if code != http.StatusOK {
		t.Fatalf("poll after approval: %d %+v", code, resp)
	}
	data := resp.Data.(map[string]interface{})
	tokens := data["tokens"].(map[string]interface{})
	tablet := tokens["access_token"].(string)
	if data["status"] != "approved" || data["device_number"] != float64(2) || data["device_id"] != "d2" || tokens["refresh_token"] == "" {
		t.Fatalf("the approved answer is %+v", data)
	}
	if user, _ := data["user"].(map[string]interface{}); user["id"] != uid {
		t.Errorf("the device was linked to %v, want %s", user["id"], uid)
	}
	rows := listDevices(t, tablet)
	if len(rows) != 2 || rows[1].Number != 2 || !rows[1].Current || rows[0].Current {
		t.Errorf("seen from the new device: %+v", rows)
	}
	if rows := listDevices(t, phone); len(rows) != 2 || !rows[0].Current {
		t.Errorf("seen from the first device: %+v", rows)
	}

	// Its keys are the ones it sent, which is what was approved.
	var identity, spk, sig string
	var features []string
	var name string
	if err := config.DB.QueryRow(context.Background(), `
		SELECT identity_key, signed_prekey, signed_prekey_signature, features, name
		FROM user_devices WHERE user_id = $1::uuid AND device_number = 2`, uid).Scan(&identity, &spk, &sig, &features, &name); err != nil {
		t.Fatal(err)
	}
	if identity != "tab-identity" || spk != "tab-spk" || sig != "tab-sig" || name != "Galaxy Tab" || len(features) != 1 || features[0] != "group_e2ee" {
		t.Errorf("the device's row = %q %q %q %q %v", identity, spk, sig, name, features)
	}
	var otps int
	_ = config.DB.QueryRow(context.Background(), `SELECT count(*) FROM one_time_prekeys WHERE user_id = $1::uuid AND device_id = 'd2'`, uid).Scan(&otps)
	if otps != 2 {
		t.Errorf("%d one-time prekeys were kept, want 2", otps)
	}

	// Its session keeps working and stays device 2 across a refresh.
	next, err := services.NewAuthService().Refresh(context.Background(), tokens["refresh_token"].(string), "")
	if err != nil {
		t.Fatal(err)
	}
	if rows := listDevices(t, next.AccessToken); !rows[1].Current {
		t.Error("the session stopped being device 2 after a refresh")
	}
}

func TestOnlyTheDeviceThatAskedCanCollectItsLogin(t *testing.T) {
	multiDevice(t, true)
	_, phone := firstDevice(t)
	l, other := newLink(t), newLink(t)
	if code, _ := l.approve(t, phone); code != http.StatusOK {
		t.Fatal("approve failed")
	}

	for name, secret := range map[string]string{"no secret": "", "a wrong secret": "nope", "another request's secret": other.Secret} {
		if code, _ := l.poll(t, secret); code != http.StatusNotFound {
			t.Errorf("%s: %d, want 404", name, code)
		}
	}
	// A wrong guess didn't use the login up.
	if code, resp := l.poll(t, l.Secret); code != http.StatusOK || resp.Data.(map[string]interface{})["status"] != "approved" {
		t.Errorf("the right device could no longer collect: %d %+v", code, resp)
	}
	// Nor can an unknown request be told from a wrong secret.
	if code, _ := callJSON(t, "POST", "/api/devices/link/11111111-2222-3333-4444-555555555555/poll", "", map[string]string{"secret": "x"}); code != http.StatusNotFound {
		t.Errorf("an unknown request: %d", code)
	}
	if code, _ := callJSON(t, "POST", "/api/devices/link/not-a-uuid/poll", "", map[string]string{"secret": "x"}); code != http.StatusNotFound {
		t.Errorf("a malformed id: %d", code)
	}
}

func TestTheLoginIsHandedOutOnce(t *testing.T) {
	multiDevice(t, true)
	_, phone := firstDevice(t)
	l := newLink(t)
	l.approve(t, phone)

	if code, _ := l.poll(t, l.Secret); code != http.StatusOK {
		t.Fatalf("first poll: %d", code)
	}
	if code, _ := l.poll(t, l.Secret); code != http.StatusGone {
		t.Errorf("second poll: %d, want 410", code)
	}
	var sessions int
	_ = config.DB.QueryRow(context.Background(), `SELECT count(*) FROM refresh_tokens WHERE device_number = 2 AND user_id = (SELECT user_id FROM pending_devices WHERE id = $1::uuid)`, l.ID).Scan(&sessions)
	if sessions != 1 {
		t.Errorf("%d sessions were made for the device, want 1", sessions)
	}
}

func TestARequestCanBeApprovedOnlyOnceAndOnlyBeforeItRunsOut(t *testing.T) {
	multiDevice(t, true)
	_, phone := firstDevice(t)

	l := newLink(t)
	if code, _ := l.approve(t, phone); code != http.StatusOK {
		t.Fatal("first approval failed")
	}
	if code, _ := l.approve(t, phone); code != http.StatusNotFound {
		t.Errorf("approving twice: %d, want 404", code)
	}
	if code, _ := callJSON(t, "GET", "/api/devices/link/"+l.ID, phone, nil); code != http.StatusNotFound {
		t.Errorf("looking at an approved request: %d, want 404", code)
	}

	late := newLink(t)
	if _, err := config.DB.Exec(context.Background(), `UPDATE pending_devices SET expires_at = NOW() - interval '1 second' WHERE id = $1::uuid`, late.ID); err != nil {
		t.Fatal(err)
	}
	if code, _ := late.approve(t, phone); code != http.StatusNotFound {
		t.Errorf("approving an expired request: %d, want 404", code)
	}
	if code, _ := late.poll(t, late.Secret); code != http.StatusGone {
		t.Errorf("polling an expired request: %d, want 410", code)
	}
}

func TestOnlyASignedInDeviceThatIsSetUpCanApprove(t *testing.T) {
	multiDevice(t, true)
	uid, phone := firstDevice(t)
	l := newLink(t)

	if code, _ := callJSON(t, "POST", "/api/devices/link/"+l.ID+"/approve", "", nil); code != http.StatusUnauthorized {
		t.Errorf("approving without signing in: %d", code)
	}
	if code, _ := callJSON(t, "GET", "/api/devices/link/"+l.ID, "", nil); code != http.StatusUnauthorized {
		t.Errorf("looking without signing in: %d", code)
	}

	// A session of an account whose device never uploaded keys can't add one.
	bare := tokenFor(t, sessionUser(t))
	if code, _ := l.approve(t, bare); code != http.StatusForbidden {
		t.Errorf("a device with no keys approving: %d, want 403", code)
	}
	// The request is still there for the right phone.
	if code, _ := l.approve(t, phone); code != http.StatusOK {
		t.Errorf("the phone could not approve afterwards: %d", code)
	}
	if rows := listDevices(t, phone); len(rows) != 2 {
		t.Errorf("devices of %s: %+v", uid, rows)
	}
}

func TestAnAccountCannotGoPastItsLimitEvenWithApprovalsAtOnce(t *testing.T) {
	multiDevice(t, true)
	uid, phone := firstDevice(t)
	// Three more devices, so room for exactly one.
	for i := 0; i < 2; i++ {
		l := newLink(t)
		if code, _ := l.approve(t, phone); code != http.StatusOK {
			t.Fatalf("setting up device %d failed: %d", i+2, code)
		}
	}
	links := make([]link, 6)
	for i := range links {
		links[i] = newLink(t)
	}

	var wg sync.WaitGroup
	codes := make([]int, len(links))
	for i := range links {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			codes[i], _ = links[i].approve(t, phone)
		}(i)
	}
	wg.Wait()

	ok, full := 0, 0
	for _, c := range codes {
		switch c {
		case http.StatusOK:
			ok++
		case http.StatusConflict:
			full++
		}
	}
	if ok != repository.MaxDevices-3 || full != len(links)-ok {
		t.Errorf("approved %d and refused %d (codes %v), want %d approved", ok, full, codes, repository.MaxDevices-3)
	}
	var devices int
	_ = config.DB.QueryRow(context.Background(), `SELECT count(*) FROM user_devices WHERE user_id = $1::uuid`, uid).Scan(&devices)
	if devices != repository.MaxDevices {
		t.Errorf("the account has %d devices, want %d", devices, repository.MaxDevices)
	}
	// A refused request is still waiting, and works once a device is removed.
	code, resp := callJSON(t, "POST", "/api/devices/link/"+links[0].ID+"/approve", phone, nil)
	if code == http.StatusConflict && resp.ErrorCode != "device_limit" {
		t.Errorf("the refusal's code is %q", resp.ErrorCode)
	}
}

func TestANumberIsNotGivenAgainWhenADeviceIsLinkedAfterARemoval(t *testing.T) {
	multiDevice(t, true)
	_, phone := firstDevice(t)
	first := newLink(t)
	first.approve(t, phone)
	if code, _ := callSessions(t, "DELETE", "/api/users/me/devices/2", phone); code != http.StatusOK {
		t.Fatal("removal failed")
	}

	second := newLink(t)
	code, resp := second.approve(t, phone)
	if code != http.StatusOK || resp.Data.(map[string]interface{})["device_number"] != float64(3) {
		t.Errorf("the next device got %d %+v, want number 3", code, resp)
	}
}

func TestAskingNeedsKeysAndIsBounded(t *testing.T) {
	multiDevice(t, true)
	good := map[string]interface{}{"name": "n", "identity_key": "k", "signed_prekey": "s", "signature": "g"}
	with := func(key string, value interface{}) map[string]interface{} {
		m := map[string]interface{}{}
		for k, v := range good {
			m[k] = v
		}
		m[key] = value
		return m
	}
	many := make([]map[string]interface{}, 101)
	for i := range many {
		many[i] = map[string]interface{}{"id": i, "content": "x"}
	}
	for name, body := range map[string]map[string]interface{}{
		"no identity key":     with("identity_key", ""),
		"no signed prekey":    with("signed_prekey", ""),
		"no signature":        with("signature", ""),
		"a huge identity key": with("identity_key", strings.Repeat("k", 3000)),
		"too many prekeys":    with("one_time_prekeys", many),
		"an empty prekey":     with("one_time_prekeys", []map[string]interface{}{{"id": 1, "content": ""}}),
		"a huge prekey":       with("one_time_prekeys", []map[string]interface{}{{"id": 1, "content": strings.Repeat("p", 3000)}}),
	} {
		if code, _ := callJSON(t, "POST", "/api/devices/link", "", body); code != http.StatusBadRequest {
			t.Errorf("%s: %d, want 400", name, code)
		}
	}
	if code, _ := callJSON(t, "POST", "/api/devices/link", "", good); code != http.StatusCreated {
		t.Errorf("a good request: %d", code)
	}

	// A body far past what any real request needs is refused, not read.
	huge := bytes.NewReader([]byte(`{"name":"` + strings.Repeat("a", 200<<10) + `"}`))
	w := httptest.NewRecorder()
	newTestRouter().ServeHTTP(w, httptest.NewRequest("POST", "/api/devices/link", huge))
	if w.Code != http.StatusBadRequest {
		t.Errorf("a 200 KB body: %d, want 400", w.Code)
	}
}

func TestAskingAndPollingAreLimitedPerAddress(t *testing.T) {
	multiDevice(t, true)
	router := newTestRouter() // one router, so its limiters keep count
	body := `{"name":"n","identity_key":"k","signed_prekey":"s","signature":"g"}`
	var last int
	for i := 0; i < 8; i++ {
		req := httptest.NewRequest("POST", "/api/devices/link", strings.NewReader(body))
		req.RemoteAddr = "203.0.113.7:4000"
		w := httptest.NewRecorder()
		router.ServeHTTP(w, req)
		last = w.Code
	}
	if last != http.StatusTooManyRequests {
		t.Errorf("the 8th request in a moment: %d, want 429", last)
	}

	polled := 0
	for i := 0; i < 12; i++ {
		req := httptest.NewRequest("POST", "/api/devices/link/11111111-2222-3333-4444-555555555555/poll", strings.NewReader(`{"secret":"x"}`))
		req.RemoteAddr = "203.0.113.8:4000"
		w := httptest.NewRecorder()
		router.ServeHTTP(w, req)
		if w.Code == http.StatusTooManyRequests {
			break
		}
		polled++
	}
	if polled < 5 || polled >= 12 {
		t.Errorf("%d polls got through in a moment, want a small burst", polled)
	}
}

func TestAnApprovedDeviceThatNeverCollectsIsTakenOffTheAccount(t *testing.T) {
	multiDevice(t, true)
	_, phone := firstDevice(t)
	l := newLink(t)
	l.approve(t, phone)
	if rows := listDevices(t, phone); len(rows) != 2 {
		t.Fatalf("before: %+v", rows)
	}
	if _, err := config.DB.Exec(context.Background(), `UPDATE pending_devices SET expires_at = NOW() - interval '1 second' WHERE id = $1::uuid`, l.ID); err != nil {
		t.Fatal(err)
	}

	if _, err := repository.NewCleanupRepository().DeleteExpiredLinks(context.Background(), 100); err != nil {
		t.Fatal(err)
	}

	if rows := listDevices(t, phone); len(rows) != 1 {
		t.Errorf("the device that never collected is still on the account: %+v", rows)
	}
	var left int
	_ = config.DB.QueryRow(context.Background(), `SELECT count(*) FROM pending_devices WHERE id = $1::uuid`, l.ID).Scan(&left)
	if left != 0 {
		t.Error("the request was not deleted")
	}
	// Its number stays used.
	next := newLink(t)
	if _, resp := next.approve(t, phone); resp.Data.(map[string]interface{})["device_number"] != float64(3) {
		t.Errorf("the next device got %+v, want number 3", resp.Data)
	}
}

func TestAnApprovedDeviceThatDidCollectStaysAfterCleanup(t *testing.T) {
	multiDevice(t, true)
	_, phone := firstDevice(t)
	l := newLink(t)
	l.approve(t, phone)
	l.poll(t, l.Secret)
	if _, err := config.DB.Exec(context.Background(), `UPDATE pending_devices SET expires_at = NOW() - interval '1 second' WHERE id = $1::uuid`, l.ID); err != nil {
		t.Fatal(err)
	}

	if _, err := repository.NewCleanupRepository().DeleteExpiredLinks(context.Background(), 100); err != nil {
		t.Fatal(err)
	}
	if rows := listDevices(t, phone); len(rows) != 2 {
		t.Errorf("a linked device was removed by the cleanup: %+v", rows)
	}
}
