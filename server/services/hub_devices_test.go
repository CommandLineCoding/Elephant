package services

import (
	"strings"
	"testing"
	"time"
)

func closedBy(c *WSClient) bool {
	select {
	case <-c.done:
		return true
	default:
		return false
	}
}

func TestAnotherDeviceDoesNotReplaceTheFirst(t *testing.T) {
	phone := connectDevice(t, "md-user1", 1)
	tablet := connectDevice(t, "md-user1", 2)
	flushHub()

	if closedBy(phone.srv) {
		t.Fatal("connecting a second device closed the first")
	}
	if Hub.clientFor("md-user1", 1) != phone.srv || Hub.clientFor("md-user1", 2) != tablet.srv {
		t.Error("the hub doesn't hold both devices")
	}
}

func TestADeviceReconnectingReplacesOnlyItself(t *testing.T) {
	phone := connectDevice(t, "md-user2", 1)
	tablet1 := connectDevice(t, "md-user2", 2)
	tablet2 := connectDevice(t, "md-user2", 2)

	select {
	case <-tablet1.readDone:
	case <-time.After(3 * time.Second):
		t.Fatal("the tablet's old connection was not closed when it reconnected")
	}
	flushHub()

	if Hub.clientFor("md-user2", 2) != tablet2.srv {
		t.Error("the tablet's old connection removed its new one")
	}
	if closedBy(phone.srv) || Hub.clientFor("md-user2", 1) != phone.srv {
		t.Error("the tablet reconnecting disturbed the phone")
	}
}

func TestEventsForAUserReachEveryDevice(t *testing.T) {
	phone := connectDevice(t, "md-user3", 1)
	tablet := connectDevice(t, "md-user3", 2)
	sender := connect(t, "md-sender3")

	sender.send(t, map[string]interface{}{"type": "typing", "receiver_id": "md-user3"})

	for name, tc := range map[string]*testClient{"phone": phone, "tablet": tablet} {
		if got := tc.read(t, "typing"); got["sender_id"] != "md-sender3" {
			t.Errorf("%s got %v", name, got)
		}
	}
}

func TestAMessageForOneDeviceReachesOnlyThatDevice(t *testing.T) {
	phone := connectDevice(t, "md-user4", 1)
	tablet := connectDevice(t, "md-user4", 2)

	if !Hub.sendToDevice("md-user4", 2, []byte(`{"type":"only_tablet"}`)) {
		t.Fatal("the tablet was not reached")
	}
	tablet.read(t, "only_tablet")
	if m, ok := phone.got("only_tablet", 300*time.Millisecond); ok {
		t.Errorf("the phone got the tablet's message: %v", m)
	}
	if Hub.sendToDevice("md-user4", 3, []byte(`{"type":"x"}`)) {
		t.Error("a device that isn't connected was reported reached")
	}
}

func TestOnlineIsAnnouncedWithTheFirstDeviceAndOfflineWithTheLast(t *testing.T) {
	setContacts(t, map[string][]string{
		"md-user5":    {"md-watcher5"},
		"md-watcher5": {"md-user5"},
	})
	watcher := connect(t, "md-watcher5")
	phone := connectDevice(t, "md-user5", 1)

	first := watcher.read(t, "user_status")
	if first["user_id"] != "md-user5" || first["online"] != true {
		t.Fatalf("expected the user to show online, got %v", first)
	}

	// A second device doesn't announce again, and the user stays online while
	// either device is connected.
	tablet := connectDevice(t, "md-user5", 2)
	if m, ok := watcher.got("user_status", 300*time.Millisecond); ok {
		t.Errorf("a second device announced %v", m)
	}
	_ = phone.phone.Close()
	<-phone.readDone
	if m, ok := watcher.got("user_status", 300*time.Millisecond); ok {
		t.Errorf("one device leaving announced %v", m)
	}
	if !Hub.IsOnline("md-user5") {
		t.Error("the user showed offline with a device still connected")
	}

	_ = tablet.phone.Close()
	for {
		m := watcher.read(t, "user_status")
		if m["user_id"] == "md-user5" && m["online"] == false {
			break
		}
	}
	if Hub.IsOnline("md-user5") {
		t.Error("the user showed online with no device connected")
	}
}

func TestACallGoesOnWhileAnotherDeviceDropsAndEndsWithTheLast(t *testing.T) {
	setCallTimes(t, time.Minute, 300*time.Millisecond)
	friends(t, "md-alice6", "md-bob6")
	alice := connect(t, "md-alice6")
	bob1 := connectDevice(t, "md-bob6", 1)
	bob2 := connectDevice(t, "md-bob6", 2)

	offer(alice, t, "md6", "md-bob6", "x")
	bob1.read(t, "call_offer")
	bob1.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md6", "content": "y"})
	alice.read(t, "call_answer")

	_ = bob2.phone.Close()
	<-bob2.readDone
	if m, ok := alice.got("call_hangup", 700*time.Millisecond); ok {
		t.Fatalf("the call ended when a device that wasn't on it dropped: %v", m)
	}

	_ = bob1.phone.Close()
	if got := alice.read(t, "call_hangup"); got["reason"] != "disconnected" {
		t.Errorf("alice was told %v", got)
	}
}

func TestSigningADeviceOutClosesOnlyItsOwnConnection(t *testing.T) {
	phone := NewWSClient("md-user7", nil)
	phone.SessionID = "phone-session"
	tablet := NewWSClient("md-user7", nil)
	tablet.Device = 2
	tablet.SessionID = "tablet-session"
	Hub.mu.Lock()
	Hub.clients["md-user7"] = map[int]*WSClient{1: phone, 2: tablet}
	Hub.mu.Unlock()
	t.Cleanup(func() {
		Hub.mu.Lock()
		delete(Hub.clients, "md-user7")
		Hub.mu.Unlock()
	})

	Hub.DisconnectSession("md-user7", "tablet-session")

	if !closedBy(tablet) {
		t.Error("the tablet's connection stayed open")
	}
	if closedBy(phone) {
		t.Error("signing the tablet out closed the phone")
	}
}

func TestDisconnectClosesEveryDevice(t *testing.T) {
	phone := NewWSClient("md-user8", nil)
	tablet := NewWSClient("md-user8", nil)
	tablet.Device = 2
	Hub.mu.Lock()
	Hub.clients["md-user8"] = map[int]*WSClient{1: phone, 2: tablet}
	Hub.mu.Unlock()
	t.Cleanup(func() {
		Hub.mu.Lock()
		delete(Hub.clients, "md-user8")
		Hub.mu.Unlock()
	})

	Hub.Disconnect("md-user8")

	if !closedBy(phone) || !closedBy(tablet) {
		t.Errorf("phone closed=%v, tablet closed=%v", closedBy(phone), closedBy(tablet))
	}
}

func TestAUserIsMissedOnlyWhenNoDeviceTookTheMessage(t *testing.T) {
	gone := NewWSClient("md-user9", nil)
	gone.Close()
	live := NewWSClient("md-user9", nil)
	live.Device = 2
	allGone := NewWSClient("md-user10", nil)
	allGone.Close()
	Hub.mu.Lock()
	Hub.clients["md-user9"] = map[int]*WSClient{1: gone, 2: live}
	Hub.clients["md-user10"] = map[int]*WSClient{1: allGone}
	Hub.mu.Unlock()
	t.Cleanup(func() {
		Hub.mu.Lock()
		delete(Hub.clients, "md-user9")
		delete(Hub.clients, "md-user10")
		Hub.mu.Unlock()
	})

	missed := Hub.sendToUsers([]string{"md-user9", "md-user10", "md-nobody"}, "", []byte(`{}`))

	got := strings.Join(missed, ",")
	if !strings.Contains(got, "md-user10") || !strings.Contains(got, "md-nobody") || strings.Contains(got, "md-user9") {
		t.Errorf("missed = %v, want the user with no live device and the offline one, not the one with a live tablet", missed)
	}
}
