package services

import (
	"testing"
	"time"
)

// Calls with several devices on either end. An offer is sealed once for each
// of the callee's devices; the first to answer takes the call, and from then on
// it is between that device and the caller's.

func sealed(user string, devices map[int]string) []map[string]interface{} {
	var out []map[string]interface{}
	for d, c := range devices {
		out = append(out, map[string]interface{}{"user_id": user, "device": d, "content": c})
	}
	return out
}

// offerCopies places a call from tc with one sealed offer for each callee device.
func offerCopies(tc *testClient, t *testing.T, callID, to string, devices map[int]string) {
	t.Helper()
	endCall(t, callID)
	tc.send(t, map[string]interface{}{"type": "call_offer", "call_id": callID, "receiver_id": to, "copies": sealed(to, devices)})
}

func never(t *testing.T, tc *testClient, msgType string, what string) {
	t.Helper()
	if m, ok := tc.got(msgType, 300*time.Millisecond); ok {
		t.Errorf("%s: got %v", what, m)
	}
}

func TestEveryDeviceOfTheCalleeRingsWithItsOwnOffer(t *testing.T) {
	friends(t, "md-alice", "md-bob")
	alice := connect(t, "md-alice")
	bob1 := connectDevice(t, "md-bob", 1)
	bob2 := connectDevice(t, "md-bob", 2)

	offerCopies(alice, t, "md1", "md-bob", map[int]string{1: "offer-for-1", 2: "offer-for-2"})

	got1 := bob1.read(t, "call_offer")
	if got1["content"] != "offer-for-1" || got1["sender_id"] != "md-alice" || got1["sender_device"] != float64(1) {
		t.Errorf("device 1 got %v", got1)
	}
	got2 := bob2.read(t, "call_offer")
	if got2["content"] != "offer-for-2" || got2["sender_device"] != float64(1) {
		t.Errorf("device 2 got %v", got2)
	}
}

func TestTheOfferSaysWhichDeviceOfTheCallerPlacedIt(t *testing.T) {
	friends(t, "md2-alice", "md2-bob")
	alice2 := connectDevice(t, "md2-alice", 2)
	connectDevice(t, "md2-alice", 1)
	bob := connect(t, "md2-bob")

	offerCopies(alice2, t, "md2", "md2-bob", map[int]string{1: "x"})
	if got := bob.read(t, "call_offer"); got["sender_device"] != float64(2) {
		t.Errorf("offer arrived as %v", got)
	}
}

func TestTheCallersOtherDevicesAreNotToldOfTheCall(t *testing.T) {
	friends(t, "md3-alice", "md3-bob")
	alice1 := connectDevice(t, "md3-alice", 1)
	alice2 := connectDevice(t, "md3-alice", 2)
	bob := connect(t, "md3-bob")

	offerCopies(alice1, t, "md3", "md3-bob", map[int]string{1: "x"})
	bob.read(t, "call_offer")
	bob.send(t, map[string]interface{}{"type": "call_ring", "call_id": "md3"})
	alice1.read(t, "call_ring")
	bob.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md3", "content": "a"})
	alice1.read(t, "call_answer")
	for _, typ := range []string{"call_ring", "call_answer", "call_offer"} {
		never(t, alice2, typ, "the caller's other device")
	}
}

func TestAnOfferWithoutCopiesRingsTheFirstDeviceOnly(t *testing.T) {
	friends(t, "md4-alice", "md4-bob")
	alice := connect(t, "md4-alice")
	bob1 := connectDevice(t, "md4-bob", 1)
	bob2 := connectDevice(t, "md4-bob", 2)

	offer(alice, t, "md4", "md4-bob", "sealed")
	if got := bob1.read(t, "call_offer"); got["content"] != "sealed" {
		t.Errorf("device 1 got %v", got)
	}
	never(t, bob2, "call_offer", "device 2 got an offer sealed for device 1")
}

func TestCopiesForSomeoneElseDoNotRingAnyone(t *testing.T) {
	friends(t, "md5-alice", "md5-bob", "md5-carol")
	alice := connect(t, "md5-alice")
	bob := connect(t, "md5-bob")
	connect(t, "md5-carol")

	endCall(t, "md5")
	alice.send(t, map[string]interface{}{"type": "call_offer", "call_id": "md5", "receiver_id": "md5-bob",
		"copies": sealed("md5-carol", map[int]string{1: "x"})})
	if got := alice.read(t, "call_hangup"); got["reason"] != "unavailable" {
		t.Errorf("caller was told %v", got)
	}
	never(t, bob, "call_offer", "bob rang with a copy meant for someone else")
}

func TestTheFirstDeviceToAnswerTakesTheCall(t *testing.T) {
	friends(t, "md6-alice", "md6-bob")
	alice := connect(t, "md6-alice")
	bob1 := connectDevice(t, "md6-bob", 1)
	bob2 := connectDevice(t, "md6-bob", 2)
	offerCopies(alice, t, "md6", "md6-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	bob2.read(t, "call_offer")

	bob2.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md6", "content": "answer-2"})
	got := alice.read(t, "call_answer")
	if got["content"] != "answer-2" || got["sender_device"] != float64(2) || got["sender_id"] != "md6-bob" {
		t.Errorf("the answer arrived as %v", got)
	}
	if got := bob1.read(t, "call_hangup"); got["reason"] != "answered_elsewhere" {
		t.Errorf("the other device was told %v", got)
	}

	// A late answer from the other device changes nothing.
	bob1.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md6", "content": "answer-1"})
	never(t, alice, "call_answer", "a second answer reached the caller")
	if cl := calls.lookupAny("md6"); cl == nil || cl.calleeDevice != 2 {
		t.Errorf("the call = %+v, want it answered by device 2", cl)
	}
}

func TestADeviceNotRungCannotAnswer(t *testing.T) {
	friends(t, "md7-alice", "md7-bob")
	alice := connect(t, "md7-alice")
	bob1 := connectDevice(t, "md7-bob", 1)
	bob3 := connectDevice(t, "md7-bob", 3)
	offerCopies(alice, t, "md7", "md7-bob", map[int]string{1: "o1"})
	bob1.read(t, "call_offer")

	bob3.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md7", "content": "sneaky"})
	never(t, alice, "call_answer", "a device that was never rung answered")
	bob3.send(t, map[string]interface{}{"type": "call_hangup", "call_id": "md7", "reason": "declined"})
	never(t, alice, "call_hangup", "a device that was never rung ended the call")
	if calls.lookupAny("md7") == nil {
		t.Error("the call was ended by a device it never rang")
	}
}

func TestAnAnsweredCallIsBetweenTwoDevicesOnly(t *testing.T) {
	friends(t, "md8-alice", "md8-bob")
	alice1 := connectDevice(t, "md8-alice", 1)
	alice2 := connectDevice(t, "md8-alice", 2)
	bob1 := connectDevice(t, "md8-bob", 1)
	bob2 := connectDevice(t, "md8-bob", 2)
	offerCopies(alice1, t, "md8", "md8-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	bob2.read(t, "call_offer")
	bob2.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md8", "content": "a2"})
	alice1.read(t, "call_answer")
	bob1.read(t, "call_hangup")

	// The caller's candidates go to the device that answered, and it is the
	// only one to get them.
	alice1.send(t, map[string]interface{}{"type": "call_ice", "call_id": "md8", "content": "from-alice"})
	if got := bob2.read(t, "call_ice"); got["content"] != "from-alice" || got["sender_device"] != float64(1) {
		t.Errorf("the answering device got %v", got)
	}
	never(t, bob1, "call_ice", "the callee's other device got a candidate")

	// And the answering device's candidates go to the caller's device.
	bob2.send(t, map[string]interface{}{"type": "call_ice", "call_id": "md8", "content": "from-bob"})
	if got := alice1.read(t, "call_ice"); got["content"] != "from-bob" || got["sender_device"] != float64(2) {
		t.Errorf("the caller's device got %v", got)
	}
	never(t, alice2, "call_ice", "the caller's other device got a candidate")

	// Devices that aren't in the call can't feed it.
	bob1.send(t, map[string]interface{}{"type": "call_ice", "call_id": "md8", "content": "intruder"})
	alice2.send(t, map[string]interface{}{"type": "call_ice", "call_id": "md8", "content": "intruder"})
	never(t, alice1, "call_ice", "a device outside the call sent a candidate")
	never(t, bob2, "call_ice", "a device outside the call sent a candidate")

	// A change to the call, such as video, takes the same road.
	alice1.send(t, map[string]interface{}{"type": "call_update", "call_id": "md8", "content": "video-offer"})
	if got := bob2.read(t, "call_update"); got["content"] != "video-offer" {
		t.Errorf("update arrived as %v", got)
	}
	never(t, bob1, "call_update", "the callee's other device got the update")
	bob1.send(t, map[string]interface{}{"type": "call_update", "call_id": "md8", "content": "intruder"})
	never(t, alice1, "call_update", "a device outside the call sent an update")

	// Only the two devices can end it.
	bob1.send(t, map[string]interface{}{"type": "call_hangup", "call_id": "md8", "reason": "ended"})
	alice2.send(t, map[string]interface{}{"type": "call_hangup", "call_id": "md8", "reason": "ended"})
	never(t, alice1, "call_hangup", "a device outside the call hung up")
	if calls.lookupAny("md8") == nil {
		t.Fatal("the call was ended by a device that wasn't in it")
	}
	bob2.send(t, map[string]interface{}{"type": "call_hangup", "call_id": "md8", "reason": "ended"})
	if got := alice1.read(t, "call_hangup"); got["reason"] != "ended" || got["sender_device"] != float64(2) {
		t.Errorf("hang up arrived as %v", got)
	}
}

func TestACallerOnTheirSecondDeviceIsAnsweredThere(t *testing.T) {
	friends(t, "md9-alice", "md9-bob")
	alice1 := connectDevice(t, "md9-alice", 1)
	alice2 := connectDevice(t, "md9-alice", 2)
	bob := connect(t, "md9-bob")
	offerCopies(alice2, t, "md9", "md9-bob", map[int]string{1: "o1"})
	bob.read(t, "call_offer")
	bob.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md9", "content": "a"})
	if got := alice2.read(t, "call_answer"); got["content"] != "a" {
		t.Errorf("answer arrived as %v", got)
	}
	never(t, alice1, "call_answer", "the caller's first device got the answer")
	bob.send(t, map[string]interface{}{"type": "call_hangup", "call_id": "md9", "reason": "ended"})
	alice2.read(t, "call_hangup")
	never(t, alice1, "call_hangup", "the caller's first device was told of the hang up")
}

func TestCandidatesBeforeTheAnswerAreNotRelayedForSeveralDevices(t *testing.T) {
	friends(t, "md10-alice", "md10-bob")
	alice := connect(t, "md10-alice")
	bob1 := connectDevice(t, "md10-bob", 1)
	bob2 := connectDevice(t, "md10-bob", 2)
	offerCopies(alice, t, "md10", "md10-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	bob2.read(t, "call_offer")

	alice.send(t, map[string]interface{}{"type": "call_ice", "call_id": "md10", "content": "early"})
	never(t, bob1, "call_ice", "device 1 got a candidate sealed for no one")
	never(t, bob2, "call_ice", "device 2 got a candidate sealed for no one")
}

func TestTurningTheCallDownOnOneDeviceStopsTheOthers(t *testing.T) {
	friends(t, "md11-alice", "md11-bob")
	alice := connect(t, "md11-alice")
	bob1 := connectDevice(t, "md11-bob", 1)
	bob2 := connectDevice(t, "md11-bob", 2)
	offerCopies(alice, t, "md11", "md11-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	bob2.read(t, "call_offer")

	bob2.send(t, map[string]interface{}{"type": "call_hangup", "call_id": "md11", "reason": "declined"})
	if got := alice.read(t, "call_hangup"); got["reason"] != "declined" {
		t.Errorf("the caller was told %v", got)
	}
	if got := bob1.read(t, "call_hangup"); got["reason"] != "declined_elsewhere" {
		t.Errorf("the other device was told %v", got)
	}
	never(t, bob2, "call_hangup", "the device that declined was told again")
}

func TestTheCallerGivingUpStopsEveryDeviceThatRings(t *testing.T) {
	friends(t, "md12-alice", "md12-bob")
	alice := connect(t, "md12-alice")
	bob1 := connectDevice(t, "md12-bob", 1)
	bob2 := connectDevice(t, "md12-bob", 2)
	offerCopies(alice, t, "md12", "md12-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	bob2.read(t, "call_offer")

	alice.send(t, map[string]interface{}{"type": "call_hangup", "call_id": "md12", "reason": "ended"})
	for i, bob := range []*testClient{bob1, bob2} {
		if got := bob.read(t, "call_hangup"); got["reason"] != "ended" {
			t.Errorf("device %d was told %v", i+1, got)
		}
	}
}

func TestADeviceThatConnectsLaterRingsWithItsOwnOffer(t *testing.T) {
	friends(t, "md13-alice", "md13-bob")
	pinged := withPush(t, "md13-bob")
	alice := connect(t, "md13-alice")
	bob1 := connectDevice(t, "md13-bob", 1)

	offerCopies(alice, t, "md13", "md13-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	// Device 2 is closed: it is woken.
	waitFor(t, "the ping for the closed device", func() bool { return len(pinged()) == 1 })

	bob2 := connectDevice(t, "md13-bob", 2)
	if got := bob2.read(t, "call_offer"); got["content"] != "o2" || got["sender_id"] != "md13-alice" {
		t.Errorf("the device that connected got %v", got)
	}
}

func TestADeviceThatConnectsAfterTheCallWasAnsweredDoesNotRing(t *testing.T) {
	friends(t, "md14-alice", "md14-bob")
	withPush(t, "md14-bob")
	alice := connect(t, "md14-alice")
	bob1 := connectDevice(t, "md14-bob", 1)
	offerCopies(alice, t, "md14", "md14-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	bob1.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md14", "content": "a"})
	alice.read(t, "call_answer")

	bob2 := connectDevice(t, "md14-bob", 2)
	never(t, bob2, "call_offer", "a device that connected after the answer rang")
}

func TestTheCallerDroppingEndsItEvenWithAnotherDeviceOnline(t *testing.T) {
	friends(t, "md15-alice", "md15-bob")
	alice1 := connectDevice(t, "md15-alice", 1)
	connectDevice(t, "md15-alice", 2)
	bob := connect(t, "md15-bob")
	offerCopies(alice1, t, "md15", "md15-bob", map[int]string{1: "o1"})
	bob.read(t, "call_offer")

	_ = alice1.phone.Close()
	if got := bob.read(t, "call_hangup"); got["reason"] != "disconnected" {
		t.Errorf("bob was told %v", got)
	}
}

func TestAnotherDeviceOfTheCallerDroppingDoesNotEndTheCall(t *testing.T) {
	friends(t, "md16-alice", "md16-bob")
	alice1 := connectDevice(t, "md16-alice", 1)
	alice2 := connectDevice(t, "md16-alice", 2)
	bob := connect(t, "md16-bob")
	offerCopies(alice1, t, "md16", "md16-bob", map[int]string{1: "o1"})
	bob.read(t, "call_offer")

	_ = alice2.phone.Close()
	<-alice2.readDone
	never(t, bob, "call_hangup", "the call ended because a device that isn't in it dropped")
	if calls.lookupAny("md16") == nil {
		t.Error("the call was gone")
	}
}

func TestAnAnsweredCallEndsWhenItsDeviceGoesEvenIfTheirOtherDeviceIsOnline(t *testing.T) {
	setCallTimes(t, time.Minute, 200*time.Millisecond)
	friends(t, "md17-alice", "md17-bob")
	alice := connect(t, "md17-alice")
	bob1 := connectDevice(t, "md17-bob", 1)
	bob2 := connectDevice(t, "md17-bob", 2)
	offerCopies(alice, t, "md17", "md17-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	bob2.read(t, "call_offer")
	bob2.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md17", "content": "a"})
	alice.read(t, "call_answer")
	bob1.read(t, "call_hangup")

	// Device 2 is in the call; device 1 being online doesn't keep it alive.
	_ = bob2.phone.Close()
	if got := alice.read(t, "call_hangup"); got["reason"] != "disconnected" {
		t.Errorf("alice was told %v", got)
	}
}

func TestAnAnsweredCallSurvivesTheOtherDeviceGoing(t *testing.T) {
	setCallTimes(t, time.Minute, 200*time.Millisecond)
	friends(t, "md18-alice", "md18-bob")
	alice := connect(t, "md18-alice")
	bob1 := connectDevice(t, "md18-bob", 1)
	bob2 := connectDevice(t, "md18-bob", 2)
	offerCopies(alice, t, "md18", "md18-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	bob2.read(t, "call_offer")
	bob2.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md18", "content": "a"})
	alice.read(t, "call_answer")
	bob1.read(t, "call_hangup")

	_ = bob1.phone.Close()
	<-bob1.readDone
	never(t, alice, "call_hangup", "the call ended because the device that isn't in it dropped")
}

func TestDecliningWithoutAWebSocketStopsTheOtherDevices(t *testing.T) {
	friends(t, "md19-alice", "md19-bob")
	alice := connect(t, "md19-alice")
	bob1 := connectDevice(t, "md19-bob", 1)
	offerCopies(alice, t, "md19", "md19-bob", map[int]string{1: "o1"})
	bob1.read(t, "call_offer")

	if !DeclineCall("md19-bob", "md19") {
		t.Fatal("the call could not be declined")
	}
	if got := alice.read(t, "call_hangup"); got["reason"] != "declined" {
		t.Errorf("alice was told %v", got)
	}
	if got := bob1.read(t, "call_hangup"); got["reason"] != "declined_elsewhere" {
		t.Errorf("the ringing device was told %v", got)
	}
}

func TestRingingIsReportedOnlyFromADeviceThatRang(t *testing.T) {
	friends(t, "md20-alice", "md20-bob")
	alice := connect(t, "md20-alice")
	bob1 := connectDevice(t, "md20-bob", 1)
	bob2 := connectDevice(t, "md20-bob", 2)
	offerCopies(alice, t, "md20", "md20-bob", map[int]string{1: "o1"})
	bob1.read(t, "call_offer")

	bob2.send(t, map[string]interface{}{"type": "call_ring", "call_id": "md20"})
	never(t, alice, "call_ring", "a device that never rang reported ringing")
	bob1.send(t, map[string]interface{}{"type": "call_ring", "call_id": "md20"})
	if got := alice.read(t, "call_ring"); got["sender_device"] != float64(1) {
		t.Errorf("ring arrived as %v", got)
	}
}

func TestADeviceStillClosedIsWokenOnceMoreWhenAnotherAnswers(t *testing.T) {
	friends(t, "md21-alice", "md21-bob")
	pinged := withPush(t, "md21-bob")
	alice := connect(t, "md21-alice")
	bob1 := connectDevice(t, "md21-bob", 1)
	offerCopies(alice, t, "md21", "md21-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	waitFor(t, "the first ping", func() bool { return len(pinged()) == 1 })

	bob1.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md21", "content": "a"})
	alice.read(t, "call_answer")
	waitFor(t, "the ping that stops the closed device ringing", func() bool { return len(pinged()) == 2 })
}

func TestNoMorePingWhenEveryDeviceWasRung(t *testing.T) {
	friends(t, "md22-alice", "md22-bob")
	pinged := withPush(t, "md22-bob")
	alice := connect(t, "md22-alice")
	bob1 := connectDevice(t, "md22-bob", 1)
	bob2 := connectDevice(t, "md22-bob", 2)
	offerCopies(alice, t, "md22", "md22-bob", map[int]string{1: "o1", 2: "o2"})
	bob1.read(t, "call_offer")
	bob2.read(t, "call_offer")
	bob1.send(t, map[string]interface{}{"type": "call_answer", "call_id": "md22", "content": "a"})
	alice.read(t, "call_answer")
	time.Sleep(150 * time.Millisecond)
	if got := pinged(); len(got) != 0 {
		t.Errorf("pings sent although every device was connected: %v", got)
	}
}
