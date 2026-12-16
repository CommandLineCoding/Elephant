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
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/commandlinecoding/elephant/server/services"
	"github.com/gorilla/websocket"
)

// phone is one device's live connection, with everything the server sent it.
type phone struct {
	conn  *websocket.Conn
	inbox chan map[string]interface{}
}

func dialDevice(t *testing.T, srv *httptest.Server, token string) *phone {
	t.Helper()
	hubOnce.Do(func() { go services.Hub.Run() })
	conn, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http")+"/api/ws?token="+token, nil)
	if err != nil {
		t.Fatal(err)
	}
	p := &phone{conn: conn, inbox: make(chan map[string]interface{}, 64)}
	t.Cleanup(func() { _ = conn.Close() })
	go func() {
		defer close(p.inbox)
		for {
			_, b, err := conn.ReadMessage()
			if err != nil {
				return
			}
			var m map[string]interface{}
			if json.Unmarshal(b, &m) == nil {
				p.inbox <- m
			}
		}
	}()
	return p
}

func (p *phone) send(t *testing.T, v map[string]interface{}) {
	t.Helper()
	if err := p.conn.WriteJSON(v); err != nil {
		t.Fatal(err)
	}
}

// next returns the next frame of a type, skipping presence frames.
func (p *phone) next(t *testing.T, kind string) map[string]interface{} {
	t.Helper()
	deadline := time.After(3 * time.Second)
	for {
		select {
		case m, ok := <-p.inbox:
			if !ok {
				t.Fatalf("the connection closed while waiting for %s", kind)
			}
			if m["type"] == kind {
				return m
			}
		case <-deadline:
			t.Fatalf("timed out waiting for a %s frame", kind)
		}
	}
}

// none reports a frame of the type arriving within a moment.
func (p *phone) none(kind string) (map[string]interface{}, bool) {
	deadline := time.After(400 * time.Millisecond)
	for {
		select {
		case m, ok := <-p.inbox:
			if !ok {
				return nil, false
			}
			if m["type"] == kind {
				return m, true
			}
		case <-deadline:
			return nil, false
		}
	}
}

type twoAccounts struct {
	alice, bob     accountWithTwoDevices
	a1, a2, b1, b2 *phone
}

func fanOutSetup(t *testing.T) twoAccounts {
	t.Helper()
	multiDevice(t, true)
	srv := httptest.NewServer(newTestRouter())
	t.Cleanup(srv.Close)
	w := twoAccounts{alice: twoDevices(t), bob: twoDevices(t)}
	w.a1, w.a2 = dialDevice(t, srv, w.alice.phone.AccessToken), dialDevice(t, srv, w.alice.tablet.AccessToken)
	w.b1, w.b2 = dialDevice(t, srv, w.bob.phone.AccessToken), dialDevice(t, srv, w.bob.tablet.AccessToken)
	time.Sleep(150 * time.Millisecond) // let the hub register all four
	return w
}

type copyJSON = map[string]interface{}

func cp(user string, device int, content string) copyJSON {
	return copyJSON{"user_id": user, "device": device, "content": content}
}

// chat is a direct message from Alice's phone to Bob with the given copies.
func (w twoAccounts) chat(id string, copies ...copyJSON) map[string]interface{} {
	return map[string]interface{}{"type": "chat", "receiver_id": w.bob.uid, "message_id": id, "copies": copies}
}

func (w twoAccounts) allCopies(id string) []copyJSON {
	return []copyJSON{
		cp(w.bob.uid, 1, "for-bob-1-"+id), cp(w.bob.uid, 2, "for-bob-2-"+id), cp(w.alice.uid, 2, "for-alice-2-"+id),
	}
}

func storedContent(t *testing.T, id string) (content string, device int, found bool) {
	t.Helper()
	return storedWithin(t, id, 3*time.Second)
}

// storedWithin waits up to d for the message to be saved (it is saved after it
// is delivered).
func storedWithin(t *testing.T, id string, d time.Duration) (content string, device int, found bool) {
	t.Helper()
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) {
		err := config.DB.QueryRow(context.Background(),
			`SELECT content, content_device FROM messages WHERE id = $1::uuid`, id).Scan(&content, &device)
		if err == nil {
			return content, device, true
		}
		time.Sleep(20 * time.Millisecond)
	}
	return "", 0, false
}

func copyRows(t *testing.T, id string) map[string]string {
	t.Helper()
	rows, err := config.DB.Query(context.Background(),
		`SELECT target_user::text || '/' || target_device, content FROM message_copies WHERE message_id = $1::uuid`, id)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	out := map[string]string{}
	for rows.Next() {
		var k, v string
		if err := rows.Scan(&k, &v); err != nil {
			t.Fatal(err)
		}
		out[k] = v
	}
	return out
}

func TestEachDeviceGetsItsOwnCopyAndNoOneElses(t *testing.T) {
	w := fanOutSetup(t)
	id := services.NewSessionID()

	w.a1.send(t, w.chat(id, w.allCopies(id)...))

	got1, got2 := w.b1.next(t, "chat"), w.b2.next(t, "chat")
	if got1["content"] != "for-bob-1-"+id || got2["content"] != "for-bob-2-"+id {
		t.Errorf("bob's devices got %q and %q", got1["content"], got2["content"])
	}
	for name, m := range map[string]map[string]interface{}{"bob 1": got1, "bob 2": got2} {
		if _, leaked := m["copies"]; leaked {
			t.Errorf("%s was sent every device's copy", name)
		}
		if m["sender_id"] != w.alice.uid || m["message_id"] != id {
			t.Errorf("%s: %v", name, m)
		}
		if _, isSync := m["sync"]; isSync {
			t.Errorf("%s was told this was a sync copy", name)
		}
	}
	// Alice's other device gets the message as one she sent, with its own copy.
	sync := w.a2.next(t, "chat")
	if sync["sync"] != true || sync["sender_id"] != w.alice.uid || sync["receiver_id"] != w.bob.uid || sync["content"] != "for-alice-2-"+id {
		t.Errorf("the sync copy is %v", sync)
	}
	if _, leaked := sync["copies"]; leaked {
		t.Error("the sync copy carried every device's copy")
	}
	// The sending device gets nothing back.
	if m, ok := w.a1.none("chat"); ok {
		t.Errorf("the sending device was sent its own message: %v", m)
	}
}

func TestOnlyTheRightCopiesAreStored(t *testing.T) {
	w := fanOutSetup(t)
	id := services.NewSessionID()

	w.a1.send(t, w.chat(id, w.allCopies(id)...))
	w.b1.next(t, "chat")

	content, device, found := storedContent(t, id)
	if !found || content != "for-bob-1-"+id || device != 1 {
		t.Fatalf("the message is %q for device %d (found %v)", content, device, found)
	}
	rows := copyRows(t, id)
	if len(rows) != 2 || rows[w.bob.uid+"/2"] != "for-bob-2-"+id || rows[w.alice.uid+"/2"] != "for-alice-2-"+id {
		t.Errorf("copies = %v", rows)
	}
}

func TestSendingAgainIsHarmless(t *testing.T) {
	w := fanOutSetup(t)
	id := services.NewSessionID()

	w.a1.send(t, w.chat(id, w.allCopies(id)...))
	w.b1.next(t, "chat")
	// A retry is encrypted again, so its ciphertexts are different.
	w.a1.send(t, w.chat(id, w.allCopies(id+"-retry")...))
	w.b1.next(t, "chat")
	time.Sleep(200 * time.Millisecond)

	var n int
	_ = config.DB.QueryRow(context.Background(), `SELECT count(*) FROM messages WHERE id = $1::uuid`, id).Scan(&n)
	if n != 1 || len(copyRows(t, id)) != 2 {
		t.Errorf("%d messages and %d copies after a retry, want 1 and 2", n, len(copyRows(t, id)))
	}
	if content, _, _ := storedContent(t, id); content != "for-bob-1-"+id {
		t.Errorf("the retry overwrote the stored message: %q", content)
	}
	if rows := copyRows(t, id); rows[w.bob.uid+"/2"] != "for-bob-2-"+id {
		t.Errorf("the retry overwrote a stored copy: %v", rows)
	}
}

func TestACopyListThatIsOutOfDateIsRefusedAndNothingIsRecorded(t *testing.T) {
	w := fanOutSetup(t)
	id := services.NewSessionID()

	// The app only knows about Bob's first device.
	w.a1.send(t, w.chat(id, cp(w.bob.uid, 1, "x"), cp(w.alice.uid, 2, "y")))

	refused := w.a1.next(t, "error")
	if refused["error_code"] != "devices_changed" || refused["message_id"] != id {
		t.Fatalf("the sender was told %v", refused)
	}
	devices := refused["devices"].(map[string]interface{})
	if len(devices[w.bob.uid].([]interface{})) != 2 || len(devices[w.alice.uid].([]interface{})) != 2 {
		t.Errorf("the current lists were %v", devices)
	}
	if m, ok := w.b1.none("chat"); ok {
		t.Errorf("a refused message was delivered: %v", m)
	}
	if _, _, found := storedWithin(t, id, 500*time.Millisecond); found {
		t.Error("a refused message was stored")
	}

	// With the lists fixed, the same message goes through.
	w.a1.send(t, w.chat(id, w.allCopies(id)...))
	if w.b2.next(t, "chat")["content"] != "for-bob-2-"+id {
		t.Error("the retry didn't reach Bob's second device")
	}
}

func TestAnOlderAppCannotMessageAMultiDeviceAccount(t *testing.T) {
	w := fanOutSetup(t)
	id := services.NewSessionID()

	// No copies, as an app that doesn't know about several devices sends.
	w.a1.send(t, map[string]interface{}{"type": "chat", "receiver_id": w.bob.uid, "message_id": id, "content": "hello"})

	if refused := w.a1.next(t, "error"); refused["error_code"] != "update_required" {
		t.Errorf("the sender was told %v", refused)
	}
	if _, ok := w.b1.none("chat"); ok {
		t.Error("the message reached one of Bob's devices")
	}
	if _, _, found := storedWithin(t, id, 500*time.Millisecond); found {
		t.Error("the message was stored")
	}
}

func TestAMessageBetweenOneDeviceAccountsStillWorksWithOrWithoutCopies(t *testing.T) {
	multiDevice(t, true)
	srv := httptest.NewServer(newTestRouter())
	defer srv.Close()
	_, aliceTok := firstDevice(t)
	bob, bobTok := firstDevice(t)
	a, b := dialDevice(t, srv, aliceTok), dialDevice(t, srv, bobTok)
	time.Sleep(150 * time.Millisecond)

	// The old way.
	oldID := services.NewSessionID()
	a.send(t, map[string]interface{}{"type": "chat", "receiver_id": bob, "message_id": oldID, "content": "plain"})
	if b.next(t, "chat")["content"] != "plain" {
		t.Error("an old-style message didn't arrive")
	}
	// With one copy.
	newID := services.NewSessionID()
	a.send(t, map[string]interface{}{"type": "chat", "receiver_id": bob, "message_id": newID, "copies": []copyJSON{cp(bob, 1, "one-copy")}})
	if b.next(t, "chat")["content"] != "one-copy" {
		t.Error("a message with one copy didn't arrive")
	}
	if content, device, _ := storedContent(t, newID); content != "one-copy" || device != 1 || len(copyRows(t, newID)) != 0 {
		t.Errorf("stored %q for device %d with %d extra copies", content, device, len(copyRows(t, newID)))
	}
}

func TestACopyFrameCanBeLargeButAPlainOneStillCannot(t *testing.T) {
	w := fanOutSetup(t)
	big := strings.Repeat("c", 6000)

	id := services.NewSessionID()
	w.a1.send(t, w.chat(id, cp(w.bob.uid, 1, big), cp(w.bob.uid, 2, big), cp(w.alice.uid, 2, big)))
	if got := w.b2.next(t, "chat")["content"]; got != big {
		t.Errorf("an 18 KB frame with copies was not delivered whole (%d bytes)", len(got.(string)))
	}

	// Without copies, a frame this big is still dropped, as before.
	srv := httptest.NewServer(newTestRouter())
	defer srv.Close()
	_, aliceTok := firstDevice(t)
	bob, bobTok := firstDevice(t)
	a, b := dialDevice(t, srv, aliceTok), dialDevice(t, srv, bobTok)
	time.Sleep(150 * time.Millisecond)
	a.send(t, map[string]interface{}{"type": "chat", "receiver_id": bob, "message_id": services.NewSessionID(), "content": big})
	if m, ok := b.none("chat"); ok {
		t.Errorf("an oversize plain message was delivered: %d bytes", len(m["content"].(string)))
	}
	// And a normal one still goes through, so the connection survived.
	a.send(t, map[string]interface{}{"type": "chat", "receiver_id": bob, "message_id": services.NewSessionID(), "content": "small"})
	if b.next(t, "chat")["content"] != "small" {
		t.Error("the connection stopped working after an oversize frame")
	}
}

func TestTheRestSendRouteRefusesAMultiDeviceAccountButStillServesOthers(t *testing.T) {
	multiDevice(t, true)
	a := twoDevices(t)
	_, plainToken := firstDevice(t)
	_, plainReceiverToken := firstDevice(t)
	plainReceiver, _, _ := services.ParseToken(plainReceiverToken)

	code, resp := callJSON(t, "POST", "/api/messages", a.phone.AccessToken, map[string]string{"receiver_id": plainReceiver, "content": "x"})
	if code != http.StatusConflict || resp.ErrorCode != "update_required" {
		t.Errorf("sending from a multi-device account: %d %+v", code, resp)
	}
	code, resp = callJSON(t, "POST", "/api/messages", plainToken, map[string]string{"receiver_id": a.uid, "content": "x"})
	if code != http.StatusConflict || resp.ErrorCode != "update_required" {
		t.Errorf("sending to a multi-device account: %d %+v", code, resp)
	}
	if code, _ = callJSON(t, "POST", "/api/messages", plainToken, map[string]string{"receiver_id": plainReceiver, "content": "x"}); code != http.StatusCreated {
		t.Errorf("a message between single-device accounts: %d, want 201", code)
	}
}

func historyContents(t *testing.T, token, peer string) map[string]string {
	t.Helper()
	code, resp := callSessions(t, "GET", "/api/messages?with="+peer, token)
	if code != http.StatusOK {
		t.Fatalf("history: %d %+v", code, resp)
	}
	raw, _ := json.Marshal(resp.Data)
	var msgs []struct {
		ID      string `json:"id"`
		Content string `json:"content"`
	}
	if err := json.Unmarshal(raw, &msgs); err != nil {
		t.Fatal(err)
	}
	out := map[string]string{}
	for _, m := range msgs {
		out[m.ID] = m.Content
	}
	return out
}

func TestEachDevicesHistoryAndInboxShowItsOwnCopyAfterAFanOutSend(t *testing.T) {
	w := fanOutSetup(t)
	id := services.NewSessionID()
	w.a1.send(t, w.chat(id, w.allCopies(id)...))
	w.b2.next(t, "chat")
	if _, _, found := storedContent(t, id); !found {
		t.Fatal("the message was not stored")
	}
	var senderDevice int
	_ = config.DB.QueryRow(context.Background(), `SELECT sender_device FROM messages WHERE id = $1::uuid`, id).Scan(&senderDevice)
	if senderDevice != 1 {
		t.Errorf("the sending device was recorded as %d, want 1", senderDevice)
	}

	for name, tc := range map[string]struct {
		token, peer, want string
	}{
		"bob's first device":     {w.bob.phone.AccessToken, w.alice.uid, "for-bob-1-" + id},
		"bob's second device":    {w.bob.tablet.AccessToken, w.alice.uid, "for-bob-2-" + id},
		"alice's sending device": {w.alice.phone.AccessToken, w.bob.uid, "for-bob-1-" + id},
		"alice's other device":   {w.alice.tablet.AccessToken, w.bob.uid, "for-alice-2-" + id},
	} {
		if got := historyContents(t, tc.token, tc.peer)[id]; got != tc.want {
			t.Errorf("%s reads %q, want %q", name, got, tc.want)
		}
	}

	// The inbox shows each device the message it can read.
	for name, tc := range map[string]struct{ token, want string }{
		"bob's second device":  {w.bob.tablet.AccessToken, "for-bob-2-" + id},
		"alice's other device": {w.alice.tablet.AccessToken, "for-alice-2-" + id},
	} {
		code, resp := callSessions(t, "GET", "/api/messages/conversations", tc.token)
		raw, _ := json.Marshal(resp.Data)
		var list []struct {
			LastMessage string `json:"last_message"`
		}
		_ = json.Unmarshal(raw, &list)
		if code != http.StatusOK || len(list) != 1 || list[0].LastMessage != tc.want {
			t.Errorf("%s's inbox: %d %s", name, code, raw)
		}
	}
}

func TestAMessageSentFromASecondDeviceIsRecordedAndReadBackByIt(t *testing.T) {
	w := fanOutSetup(t)
	id := services.NewSessionID()
	// Alice's tablet (device 2) writes to Bob: copies for Bob's two devices and
	// for Alice's *other* device, the phone (device 1).
	w.a2.send(t, w.chat(id, cp(w.bob.uid, 1, "to-bob-1"), cp(w.bob.uid, 2, "to-bob-2"), cp(w.alice.uid, 1, "to-alice-1")))

	if w.b1.next(t, "chat")["content"] != "to-bob-1" || w.b2.next(t, "chat")["content"] != "to-bob-2" {
		t.Error("bob's devices didn't get their copies")
	}
	sync := w.a1.next(t, "chat")
	if sync["sync"] != true || sync["content"] != "to-alice-1" {
		t.Errorf("alice's phone got %v", sync)
	}
	if m, ok := w.a2.none("chat"); ok {
		t.Errorf("the sending tablet was sent its own message: %v", m)
	}
	if _, _, found := storedContent(t, id); !found {
		t.Fatal("not stored")
	}
	var senderDevice int
	_ = config.DB.QueryRow(context.Background(), `SELECT sender_device FROM messages WHERE id = $1::uuid`, id).Scan(&senderDevice)
	if senderDevice != 2 {
		t.Errorf("the sending device was recorded as %d, want 2", senderDevice)
	}
	// The tablet sees what it sent; the phone sees its sync copy.
	if _, ok := historyContents(t, w.alice.tablet.AccessToken, w.bob.uid)[id]; !ok {
		t.Error("the sending tablet can't see its own message")
	}
	if got := historyContents(t, w.alice.phone.AccessToken, w.bob.uid)[id]; got != "to-alice-1" {
		t.Errorf("the phone reads %q", got)
	}
}

func TestAnAccountWhoseOnlyDeviceIsNotNumberOneCanStillSendAndReadItsMessages(t *testing.T) {
	multiDevice(t, true)
	srv := httptest.NewServer(newTestRouter())
	defer srv.Close()
	a := twoDevices(t)
	// The first device is removed from the tablet, which stays as the only one.
	if code, _ := callSessions(t, "DELETE", "/api/users/me/devices/1", a.tablet.AccessToken); code != http.StatusOK {
		t.Fatalf("removing device 1: %d", code)
	}
	bob, bobTok := firstDevice(t)
	tablet, b := dialDevice(t, srv, a.tablet.AccessToken), dialDevice(t, srv, bobTok)
	time.Sleep(150 * time.Millisecond)

	// No copies: both accounts have a single device, so the plain way works.
	id := services.NewSessionID()
	tablet.send(t, map[string]interface{}{"type": "chat", "receiver_id": bob, "message_id": id, "content": "plain"})
	if b.next(t, "chat")["content"] != "plain" {
		t.Fatal("the message didn't arrive")
	}
	if _, _, found := storedContent(t, id); !found {
		t.Fatal("not stored")
	}
	var senderDevice int
	_ = config.DB.QueryRow(context.Background(), `SELECT sender_device FROM messages WHERE id = $1::uuid`, id).Scan(&senderDevice)
	if senderDevice != 2 {
		t.Errorf("the sending device was recorded as %d, want 2", senderDevice)
	}
	if got := historyContents(t, a.tablet.AccessToken, bob)[id]; got != "plain" {
		t.Errorf("the device that sent it reads %q", got)
	}
}

func TestAnEditIsRefusedWhileEitherAccountHasSeveralDevices(t *testing.T) {
	multiDevice(t, true)
	a := twoDevices(t)
	_, plainTok := firstDevice(t)
	plain, _, _ := services.ParseToken(plainTok)

	// A message between a multi-device account and a single-device one.
	var id string
	if err := config.DB.QueryRow(context.Background(),
		`INSERT INTO messages (sender_id, receiver_id, content) VALUES ($1::uuid, $2::uuid, 'orig') RETURNING id::text`, a.uid, plain).Scan(&id); err != nil {
		t.Fatal(err)
	}
	code, resp := callJSON(t, "PUT", "/api/messages/"+id, a.phone.AccessToken, map[string]string{"content": "edited"})
	if code != http.StatusConflict || resp.ErrorCode != "update_required" {
		t.Errorf("editing with several devices: %d %+v", code, resp)
	}
	var content string
	_ = config.DB.QueryRow(context.Background(), `SELECT content FROM messages WHERE id = $1::uuid`, id).Scan(&content)
	if content != "orig" {
		t.Errorf("the refused edit changed the message to %q", content)
	}

	// Two single-device accounts can still edit.
	var plainID string
	other, _ := firstDevice(t)
	senderTok := startSession(t, other, "p").AccessToken
	if err := config.DB.QueryRow(context.Background(),
		`INSERT INTO messages (sender_id, receiver_id, content) VALUES ($1::uuid, $2::uuid, 'orig') RETURNING id::text`, other, plain).Scan(&plainID); err != nil {
		t.Fatal(err)
	}
	if code, _ := callJSON(t, "PUT", "/api/messages/"+plainID, senderTok, map[string]string{"content": "edited"}); code != http.StatusOK {
		t.Errorf("a normal edit: %d", code)
	}
}

func TestFramesAndHistoryTellWhichDeviceSentAMessage(t *testing.T) {
	w := fanOutSetup(t)
	id := services.NewSessionID()
	// A reply to an existing message takes the path that adds a quote.
	var original string
	if err := config.DB.QueryRow(context.Background(),
		`INSERT INTO messages (sender_id, receiver_id, content) VALUES ($1::uuid, $2::uuid, 'orig') RETURNING id::text`, w.bob.uid, w.alice.uid).Scan(&original); err != nil {
		t.Fatal(err)
	}

	frame := w.chat(id, cp(w.bob.uid, 1, "to-bob-1"), cp(w.bob.uid, 2, "to-bob-2"), cp(w.alice.uid, 1, "to-alice-1"))
	frame["reply_to_message_id"] = original
	frame["sender_device"] = 9 // a client can't say which device it is
	w.a2.send(t, frame)

	for name, m := range map[string]map[string]interface{}{
		"bob's first device":   w.b1.next(t, "chat"),
		"bob's second device":  w.b2.next(t, "chat"),
		"alice's phone (sync)": w.a1.next(t, "chat"),
	} {
		if m["sender_device"] != float64(2) {
			t.Errorf("%s was told the sender is device %v, want 2", name, m["sender_device"])
		}
		if m["quoted_message"] == nil {
			t.Errorf("%s: the reply lost its quote: %v", name, m)
		}
	}

	// A plain message too, and the first device's number is 1.
	plain := services.NewSessionID()
	w.a1.send(t, w.chat(plain, w.allCopies(plain)...))
	if got := w.b1.next(t, "chat")["sender_device"]; got != float64(1) {
		t.Errorf("a message from device 1 says device %v", got)
	}

	// History says it too.
	if _, _, found := storedContent(t, id); !found {
		t.Fatal("not stored")
	}
	code, resp := callSessions(t, "GET", "/api/messages?with="+w.alice.uid, w.bob.phone.AccessToken)
	raw, _ := json.Marshal(resp.Data)
	var msgs []struct {
		ID           string `json:"id"`
		SenderDevice int    `json:"sender_device"`
	}
	_ = json.Unmarshal(raw, &msgs)
	got := map[string]int{}
	for _, m := range msgs {
		got[m.ID] = m.SenderDevice
	}
	if code != 200 || got[id] != 2 {
		t.Errorf("history says the sender device is %v (code %d), want 2", got[id], code)
	}
}

func TestGroupHistoryTellsWhichDeviceSentAMessage(t *testing.T) {
	g, admin, member, _ := aGroup(t)
	adminID, _, _ := services.ParseToken(admin)
	insert := func(device int, content string) {
		t.Helper()
		if _, err := config.DB.Exec(context.Background(), `
			INSERT INTO messages (sender_id, group_id, content, sender_device) VALUES ($1::uuid, $2::uuid, $3, $4)`,
			adminID, g.ID, content, device); err != nil {
			t.Fatal(err)
		}
	}
	insert(1, "from the first device")
	insert(3, "from the third device")

	code, resp := callJSON(t, "GET", "/api/groups/"+g.ID+"/messages", member, nil)
	if code != http.StatusOK {
		t.Fatalf("history: %d", code)
	}
	raw, _ := json.Marshal(resp.Data)
	var msgs []struct {
		Content      string `json:"content"`
		SenderDevice int    `json:"sender_device"`
	}
	_ = json.Unmarshal(raw, &msgs)
	got := map[string]int{}
	for _, m := range msgs {
		got[m.Content] = m.SenderDevice
	}
	if got["from the first device"] != 1 || got["from the third device"] != 3 {
		t.Errorf("sender devices = %v, want 1 and 3", got)
	}
}

func TestAGroupMessageAlsoReachesTheSendersOtherDevices(t *testing.T) {
	multiDevice(t, true)
	srv := httptest.NewServer(newTestRouter())
	defer srv.Close()
	a := twoDevices(t)
	member := sessionUser(t)
	memberTok := tokenFor(t, member)
	g, err := repository.NewGroupRepository().Create(context.Background(), "Trek", a.uid)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = config.DB.Exec(context.Background(), "DELETE FROM groups WHERE id = $1::uuid", g.ID) })
	if err := repository.NewGroupRepository().AddMember(context.Background(), g.ID, member); err != nil {
		t.Fatal(err)
	}
	phone, tablet, other := dialDevice(t, srv, a.phone.AccessToken), dialDevice(t, srv, a.tablet.AccessToken), dialDevice(t, srv, memberTok)
	time.Sleep(150 * time.Millisecond)

	id := services.NewSessionID()
	phone.send(t, map[string]interface{}{"type": "chat", "group_id": g.ID, "message_id": id, "content": "{\"type\":4,\"ciphertext\":\"x\"}"})

	got := other.next(t, "chat")
	if got["content"] != "{\"type\":4,\"ciphertext\":\"x\"}" || got["sender_device"] != float64(1) {
		t.Errorf("the member got %v", got)
	}
	if _, isSync := got["sync"]; isSync {
		t.Error("another member was told it was a sync copy")
	}
	sync := tablet.next(t, "chat")
	if sync["sync"] != true || sync["sender_id"] != a.uid || sync["group_id"] != g.ID || sync["sender_device"] != float64(1) {
		t.Errorf("the sender's other device got %v", sync)
	}
	if m, ok := phone.none("chat"); ok {
		t.Errorf("the sending device was sent its own message: %v", m)
	}
}
