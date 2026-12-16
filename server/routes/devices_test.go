package routes

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/commandlinecoding/elephant/server/services"
	"github.com/gorilla/websocket"
)

// accountWithTwoDevices has a phone (device 1) and a tablet (device 2), each
// with its own keys and its own signed-in session.
type accountWithTwoDevices struct {
	uid           string
	phone, tablet *services.TokenPair
}

func twoDevices(t *testing.T) accountWithTwoDevices {
	t.Helper()
	uid := sessionUser(t)
	repo := repository.NewE2EERepository()
	for _, device := range []string{repository.MainDevice, "d2"} {
		if _, err := config.DB.Exec(context.Background(), `UPDATE users SET next_device_number = GREATEST(next_device_number, 3) WHERE id = $1::uuid`, uid); err != nil {
			t.Fatal(err)
		}
		err := repo.SaveDeviceKeys(context.Background(), uid, models.UploadKeysReq{
			DeviceID: device, IdentityKey: "key-" + device, SignedPrekey: "spk", Signature: "sig",
			OneTimePrekeys: []models.OneTimeKeyReq{{ID: 1, Content: "otp-" + device}},
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	a := accountWithTwoDevices{uid: uid, phone: startSession(t, uid, "Pixel 8"), tablet: startSession(t, uid, "Galaxy Tab S9")}
	if _, err := config.DB.Exec(context.Background(),
		`UPDATE refresh_tokens SET device_number = 2 WHERE session_id = $1::uuid`, a.tablet.SessionID); err != nil {
		t.Fatal(err)
	}
	return a
}

type deviceRow struct {
	Number  int  `json:"device_number"`
	Current bool `json:"current"`
}

func listDevices(t *testing.T, token string) []deviceRow {
	t.Helper()
	code, resp := callSessions(t, "GET", "/api/users/me/devices", token)
	if code != http.StatusOK || !resp.Success {
		t.Fatalf("list devices: %d %+v", code, resp)
	}
	raw, _ := json.Marshal(resp.Data)
	var rows []deviceRow
	if err := json.Unmarshal(raw, &rows); err != nil {
		t.Fatal(err)
	}
	return rows
}

func TestDeviceListShowsEachDeviceAndMarksThisOne(t *testing.T) {
	a := twoDevices(t)

	for name, tc := range map[string]struct {
		token   string
		current int
	}{
		"phone":                     {a.phone.AccessToken, 1},
		"tablet":                    {a.tablet.AccessToken, 2},
		"a token without a session": {legacyAccessToken(t, a.uid), 1},
	} {
		rows := listDevices(t, tc.token)
		if len(rows) != 2 || rows[0].Number != 1 || rows[1].Number != 2 {
			t.Fatalf("%s sees %+v", name, rows)
		}
		for _, r := range rows {
			if r.Current != (r.Number == tc.current) {
				t.Errorf("%s: device %d has current=%v", name, r.Number, r.Current)
			}
		}
	}
}

func TestDevicesNeedASignedInUser(t *testing.T) {
	for method, path := range map[string]string{"GET": "/api/users/me/devices", "DELETE": "/api/users/me/devices/2"} {
		if code, _ := callSessions(t, method, path, ""); code != http.StatusUnauthorized {
			t.Errorf("%s without a token: %d", method, code)
		}
	}
}

func TestADeviceKeepsItsNumberWhenItsSessionRefreshes(t *testing.T) {
	a := twoDevices(t)
	next, err := services.NewAuthService().Refresh(context.Background(), a.tablet.RefreshToken, "")
	if err != nil {
		t.Fatal(err)
	}
	for _, r := range listDevices(t, next.AccessToken) {
		if r.Current != (r.Number == 2) {
			t.Errorf("after a refresh, device %d has current=%v", r.Number, r.Current)
		}
	}
}

func TestRemovingADeviceCutsItOffAndKeepsTheRest(t *testing.T) {
	hubOnce.Do(func() { go services.Hub.Run() })
	a := twoDevices(t)
	if _, err := config.DB.Exec(context.Background(), `
		INSERT INTO messages (id, sender_id, receiver_id, content) VALUES (gen_random_uuid(), $1::uuid, $1::uuid, 'x')`, a.uid); err != nil {
		t.Fatal(err)
	}
	if _, err := config.DB.Exec(context.Background(), `
		INSERT INTO message_copies (message_id, target_user, target_device, content)
		SELECT id, $1::uuid, 2, 'for the tablet' FROM messages WHERE sender_id = $1::uuid`, a.uid); err != nil {
		t.Fatal(err)
	}

	srv := httptest.NewServer(newTestRouter())
	defer srv.Close()
	dial := func(token string) (*websocket.Conn, error) {
		conn, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http")+"/api/ws?token="+token, nil)
		return conn, err
	}
	phoneConn, err := dial(a.phone.AccessToken)
	if err != nil {
		t.Fatal(err)
	}
	defer phoneConn.Close()
	tabletConn, err := dial(a.tablet.AccessToken)
	if err != nil {
		t.Fatal(err)
	}
	defer tabletConn.Close()
	time.Sleep(100 * time.Millisecond) // let the hub register both

	if code, resp := callSessions(t, "DELETE", "/api/users/me/devices/2", a.phone.AccessToken); code != http.StatusOK || !resp.Success {
		t.Fatalf("remove: %d %+v", code, resp)
	}

	// The tablet's connection is closed at once.
	_ = tabletConn.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		if _, _, err := tabletConn.ReadMessage(); err != nil {
			if ne, ok := err.(interface{ Timeout() bool }); ok && ne.Timeout() {
				t.Fatal("the removed device's connection stayed open")
			}
			break
		}
	}
	// The phone is told the list changed, and stays connected.
	_ = phoneConn.SetReadDeadline(time.Now().Add(3 * time.Second))
	told := false
	for !told {
		_, b, err := phoneConn.ReadMessage()
		if err != nil {
			t.Fatalf("the phone was not told about the change: %v", err)
		}
		var m map[string]interface{}
		_ = json.Unmarshal(b, &m)
		told = m["type"] == "devices_changed"
	}

	if rows := listDevices(t, a.phone.AccessToken); len(rows) != 1 || rows[0].Number != 1 {
		t.Errorf("after removing the tablet: %+v", rows)
	}
	auth := services.NewAuthService()
	if _, err := auth.Refresh(context.Background(), a.tablet.RefreshToken, ""); err == nil {
		t.Error("the removed device could still refresh")
	}
	if _, err := auth.Refresh(context.Background(), a.phone.RefreshToken, ""); err != nil {
		t.Errorf("the other device was signed out: %v", err)
	}
	if conn, err := dial(a.tablet.AccessToken); err == nil {
		conn.Close()
		t.Error("the removed device reconnected")
	}

	var keys, otps, copies int
	_ = config.DB.QueryRow(context.Background(), `SELECT count(*) FROM user_devices WHERE user_id = $1::uuid AND device_number = 2`, a.uid).Scan(&keys)
	_ = config.DB.QueryRow(context.Background(), `SELECT count(*) FROM one_time_prekeys WHERE user_id = $1::uuid AND device_id = 'd2'`, a.uid).Scan(&otps)
	_ = config.DB.QueryRow(context.Background(), `SELECT count(*) FROM message_copies WHERE target_user = $1::uuid AND target_device = 2`, a.uid).Scan(&copies)
	if keys != 0 || otps != 0 || copies != 0 {
		t.Errorf("left behind: %d keys, %d prekeys, %d message copies", keys, otps, copies)
	}
	var phoneKeys int
	_ = config.DB.QueryRow(context.Background(), `SELECT count(*) FROM user_devices WHERE user_id = $1::uuid AND device_number = 1`, a.uid).Scan(&phoneKeys)
	if phoneKeys != 1 {
		t.Error("the phone's keys were removed")
	}
}

func TestTheOnlyDeviceCannotBeRemoved(t *testing.T) {
	uid := sessionUser(t)
	if err := repository.NewE2EERepository().SaveDeviceKeys(context.Background(), uid, models.UploadKeysReq{
		DeviceID: repository.MainDevice, IdentityKey: "k", SignedPrekey: "s", Signature: "g"}); err != nil {
		t.Fatal(err)
	}
	me := startSession(t, uid, "Pixel 8")

	if code, _ := callSessions(t, "DELETE", "/api/users/me/devices/1", me.AccessToken); code != http.StatusConflict {
		t.Errorf("removing the only device: %d, want 409", code)
	}
	if rows := listDevices(t, me.AccessToken); len(rows) != 1 {
		t.Errorf("the device went away: %+v", rows)
	}
	if _, err := services.NewAuthService().Refresh(context.Background(), me.RefreshToken, ""); err != nil {
		t.Errorf("the device was signed out: %v", err)
	}
}

func TestRemovingADeviceNeedsAValidNumberOfADeviceYouHave(t *testing.T) {
	a := twoDevices(t)
	for path, want := range map[string]int{
		"abc": http.StatusBadRequest, "0": http.StatusBadRequest, "256": http.StatusBadRequest, "-1": http.StatusBadRequest,
		"9": http.StatusNotFound,
	} {
		if code, _ := callSessions(t, "DELETE", "/api/users/me/devices/"+path, a.phone.AccessToken); code != want {
			t.Errorf("DELETE devices/%s: %d, want %d", path, code, want)
		}
	}
	if rows := listDevices(t, a.phone.AccessToken); len(rows) != 2 {
		t.Errorf("a refused removal changed the list: %+v", rows)
	}
}

func TestOneUserCannotSeeOrRemoveAnothersDevices(t *testing.T) {
	mine, theirs := twoDevices(t), twoDevices(t)

	if rows := listDevices(t, mine.phone.AccessToken); len(rows) != 2 {
		t.Fatalf("my list: %+v", rows)
	}
	// Device 2 exists on both accounts, so this checks the account too.
	if code, _ := callSessions(t, "DELETE", "/api/users/me/devices/2", mine.phone.AccessToken); code != http.StatusOK {
		t.Fatalf("removing my own device 2: %d", code)
	}
	if rows := listDevices(t, theirs.phone.AccessToken); len(rows) != 2 {
		t.Errorf("their devices were affected: %+v", rows)
	}
	if _, err := services.NewAuthService().Refresh(context.Background(), theirs.tablet.RefreshToken, ""); err != nil {
		t.Errorf("their tablet was signed out: %v", err)
	}
}

func TestRemovingTheDeviceYouAreOnSignsYouOut(t *testing.T) {
	a := twoDevices(t)
	if code, _ := callSessions(t, "DELETE", "/api/users/me/devices/2", a.tablet.AccessToken); code != http.StatusOK {
		t.Fatalf("removing this device: %d", code)
	}
	if _, err := services.NewAuthService().Refresh(context.Background(), a.tablet.RefreshToken, ""); err == nil {
		t.Error("a device that removed itself could still refresh")
	}
}

// addSecondDevice gives the person a second device with a session of its own,
// as if it had been linked, and returns that session's access token.
func addSecondDevice(t *testing.T, token string) string {
	t.Helper()
	uid, _, err := services.ParseToken(token)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := config.DB.Exec(context.Background(),
		`UPDATE users SET next_device_number = GREATEST(next_device_number, 3) WHERE id = $1::uuid`, uid); err != nil {
		t.Fatal(err)
	}
	pair := startSession(t, uid, "Second device")
	if _, err := config.DB.Exec(context.Background(),
		`UPDATE refresh_tokens SET device_number = 2 WHERE session_id = $1::uuid`, pair.SessionID); err != nil {
		t.Fatal(err)
	}
	uploadKeys(t, pair.AccessToken, "d2")
	return pair.AccessToken
}
