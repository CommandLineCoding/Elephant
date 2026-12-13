package services

import (
	"context"
	"strings"
	"testing"
	"time"
)

// groupWith makes groupID a group whose members are ids.
func groupWith(t *testing.T, groups map[string][]string) {
	t.Helper()
	groupMembersLock.Lock()
	old := groupMemberIDs
	groupMemberIDs = func(_ context.Context, groupID string) ([]string, error) {
		return groups[groupID], nil
	}
	groupMembersLock.Unlock()
	t.Cleanup(func() {
		groupMembersLock.Lock()
		groupMemberIDs = old
		groupMembersLock.Unlock()
	})
}

func startGroup(tc *testClient, t *testing.T, callID, groupID string) {
	t.Helper()
	tc.send(t, map[string]interface{}{"type": "group_call_start", "call_id": callID, "group_id": groupID})
}

func joinGroup(tc *testClient, t *testing.T, callID string) {
	t.Helper()
	tc.send(t, map[string]interface{}{"type": "group_call_join", "call_id": callID})
}

func leaveGroup(tc *testClient, t *testing.T, callID string) {
	t.Helper()
	tc.send(t, map[string]interface{}{"type": "group_call_leave", "call_id": callID})
}

func asStrings(v interface{}) []string {
	out := []string{}
	if list, ok := v.([]interface{}); ok {
		for _, x := range list {
			out = append(out, x.(string))
		}
	}
	return out
}

func TestStartingAGroupCallRingsTheOtherMembers(t *testing.T) {
	groupWith(t, map[string][]string{"gc-g1": {"gc-a", "gc-b", "gc-c"}})
	a, b, c := connect(t, "gc-a"), connect(t, "gc-b"), connect(t, "gc-c")

	startGroup(a, t, "gc1", "gc-g1")
	state := a.read(t, "group_call_state")
	if state["call_id"] != "gc1" || state["group_id"] != "gc-g1" || strings.Join(asStrings(state["participants"]), ",") != "gc-a" {
		t.Errorf("the starter was told %v", state)
	}
	for name, m := range map[string]*testClient{"b": b, "c": c} {
		ring := m.read(t, "group_call_ring")
		if ring["call_id"] != "gc1" || ring["group_id"] != "gc-g1" || ring["sender_id"] != "gc-a" {
			t.Errorf("%s was told %v", name, ring)
		}
	}
	if m, ok := a.got("group_call_ring", 200*time.Millisecond); ok {
		t.Errorf("the starter was rung: %v", m)
	}
}

func TestOnlyMembersWhoCanTakePartAreRung(t *testing.T) {
	groupWith(t, map[string][]string{"rg-g": {"rg-a", "rg-b", "rg-blocker", "rg-busy", "rg-away"}})
	setBlocks(t, [2]string{"rg-blocker", "rg-a"})
	friends(t, "rg-busy", "rg-x")
	a := connect(t, "rg-a")
	b := connect(t, "rg-b")
	blocker := connect(t, "rg-blocker")
	busy := connect(t, "rg-busy")
	x := connect(t, "rg-x")
	// rg-busy is already in a call.
	offer(busy, t, "rg-1to1", "rg-x", "x")
	x.read(t, "call_offer")

	startGroup(a, t, "rg1", "rg-g")
	b.read(t, "group_call_ring")
	for name, m := range map[string]*testClient{"the member who blocked the starter": blocker, "a member in another call": busy} {
		if got, ok := m.got("group_call_ring", 250*time.Millisecond); ok {
			t.Errorf("%s was rung: %v", name, got)
		}
	}
}

func TestOnlyAMemberCanStartAGroupCall(t *testing.T) {
	groupWith(t, map[string][]string{"om-g": {"om-a", "om-b"}})
	outsider := connect(t, "om-outsider")
	startGroup(outsider, t, "om1", "om-g")
	if got := outsider.read(t, "group_call_hangup"); got["reason"] != "unavailable" {
		t.Errorf("the outsider was told %v", got)
	}
	if groupCalls.lookup("om1") != nil {
		t.Error("a call was started by someone outside the group")
	}
}

func TestBadGroupCallIdsAreRefused(t *testing.T) {
	groupWith(t, map[string][]string{"bi-g": {"bi-a"}})
	a := connect(t, "bi-a")
	startGroup(a, t, "", "bi-g")
	a.read(t, "group_call_hangup")
	startGroup(a, t, strings.Repeat("x", 65), "bi-g")
	a.read(t, "group_call_hangup")
	a.send(t, map[string]interface{}{"type": "group_call_start", "call_id": "bi1"})
	a.read(t, "group_call_hangup")
}

func TestAGroupHasOneCallAtATime(t *testing.T) {
	groupWith(t, map[string][]string{"og-g": {"og-a", "og-b"}})
	a, b := connect(t, "og-a"), connect(t, "og-b")
	startGroup(a, t, "og1", "og-g")
	a.read(t, "group_call_state")
	b.read(t, "group_call_ring")

	startGroup(b, t, "og2", "og-g")
	if got := b.read(t, "group_call_hangup"); got["reason"] != "busy" {
		t.Errorf("the second call was refused with %v", got)
	}
	// And someone already in a call can't start another.
	groupWith(t, map[string][]string{"og-g": {"og-a", "og-b"}, "og-h": {"og-a", "og-c"}})
	startGroup(a, t, "og3", "og-h")
	if got := a.read(t, "group_call_hangup"); got["reason"] != "busy" {
		t.Errorf("a second call for someone already in one: %v", got)
	}
}

func TestJoiningAGroupCall(t *testing.T) {
	groupWith(t, map[string][]string{"jn-g": {"jn-a", "jn-b", "jn-c"}})
	a, b, c := connect(t, "jn-a"), connect(t, "jn-b"), connect(t, "jn-c")
	startGroup(a, t, "jn1", "jn-g")
	a.read(t, "group_call_state")
	b.read(t, "group_call_ring")
	c.read(t, "group_call_ring")

	joinGroup(b, t, "jn1")
	state := b.read(t, "group_call_state")
	if got := strings.Join(asStrings(state["participants"]), ","); got != "jn-a,jn-b" {
		t.Errorf("the joiner was told %q", got)
	}
	if m := a.read(t, "group_call_joined"); m["sender_id"] != "jn-b" || m["call_id"] != "jn1" {
		t.Errorf("the starter was told %v", m)
	}

	joinGroup(c, t, "jn1")
	if got := strings.Join(asStrings(c.read(t, "group_call_state")["participants"]), ","); got != "jn-a,jn-b,jn-c" {
		t.Errorf("the third was told %q", got)
	}
	for name, m := range map[string]*testClient{"a": a, "b": b} {
		if got := m.read(t, "group_call_joined"); got["sender_id"] != "jn-c" {
			t.Errorf("%s was told %v", name, got)
		}
	}
}

func TestOnlyMembersCanJoin(t *testing.T) {
	groupWith(t, map[string][]string{"mj-g": {"mj-a", "mj-b"}})
	a := connect(t, "mj-a")
	outsider := connect(t, "mj-outsider")
	startGroup(a, t, "mj1", "mj-g")
	a.read(t, "group_call_state")
	joinGroup(outsider, t, "mj1")
	if got := outsider.read(t, "group_call_hangup"); got["reason"] != "unavailable" {
		t.Errorf("the outsider was told %v", got)
	}
	if m, ok := a.got("group_call_joined", 200*time.Millisecond); ok {
		t.Errorf("the outsider joined: %v", m)
	}
	joinGroup(outsider, t, "no-such-call")
	outsider.read(t, "group_call_hangup")
}

func TestAGroupCallHoldsFourPeople(t *testing.T) {
	groupWith(t, map[string][]string{"fl-g": {"fl-a", "fl-b", "fl-c", "fl-d", "fl-e"}})
	a := connect(t, "fl-a")
	startGroup(a, t, "fl1", "fl-g")
	a.read(t, "group_call_state")
	for _, id := range []string{"fl-b", "fl-c", "fl-d"} {
		m := connect(t, id)
		joinGroup(m, t, "fl1")
		m.read(t, "group_call_state")
	}
	e := connect(t, "fl-e")
	joinGroup(e, t, "fl1")
	if got := e.read(t, "group_call_hangup"); got["reason"] != "full" {
		t.Errorf("the fifth person was told %v", got)
	}
	if _, participants := groupCalls.snapshot(groupCalls.lookup("fl1")); len(participants) != 4 {
		t.Errorf("participants: %v", participants)
	}
}

func TestPeopleWhoBlockedEachOtherCannotBeInOneCall(t *testing.T) {
	groupWith(t, map[string][]string{"bk-g": {"bk-a", "bk-b"}})
	setBlocks(t, [2]string{"bk-a", "bk-b"})
	a, b := connect(t, "bk-a"), connect(t, "bk-b")
	startGroup(a, t, "bk1", "bk-g")
	a.read(t, "group_call_state")
	joinGroup(b, t, "bk1")
	if got := b.read(t, "group_call_hangup"); got["reason"] != "unavailable" {
		t.Errorf("the blocked person was told %v", got)
	}
}

func TestSomeoneInACallCannotJoinAnother(t *testing.T) {
	groupWith(t, map[string][]string{"ij-g1": {"ij-a", "ij-b"}, "ij-g2": {"ij-c", "ij-b"}})
	a, b, c := connect(t, "ij-a"), connect(t, "ij-b"), connect(t, "ij-c")
	startGroup(a, t, "ij1", "ij-g1")
	a.read(t, "group_call_state")
	startGroup(c, t, "ij2", "ij-g2")
	c.read(t, "group_call_state")
	joinGroup(b, t, "ij1")
	b.read(t, "group_call_state")
	joinGroup(b, t, "ij2")
	// Joining the second while in the first: it finds b still in the first.
	if got := b.read(t, "group_call_hangup"); got["reason"] != "busy" {
		t.Errorf("joining a second call: %v", got)
	}
}

func TestComingBackToACallKeepsYourPlace(t *testing.T) {
	groupWith(t, map[string][]string{"rj-g": {"rj-a", "rj-b"}})
	a, b := connect(t, "rj-a"), connect(t, "rj-b")
	startGroup(a, t, "rj1", "rj-g")
	a.read(t, "group_call_state")
	joinGroup(b, t, "rj1")
	b.read(t, "group_call_state")
	a.read(t, "group_call_joined")

	joinGroup(b, t, "rj1")
	state := b.read(t, "group_call_state")
	if got := strings.Join(asStrings(state["participants"]), ","); got != "rj-a,rj-b" {
		t.Errorf("rejoining: %q", got)
	}
	if m, ok := a.got("group_call_joined", 200*time.Millisecond); ok {
		t.Errorf("a rejoin was announced as a new joiner: %v", m)
	}
}

func TestSetupMessagesPassBetweenPeopleInTheCallOnly(t *testing.T) {
	groupWith(t, map[string][]string{"sg-g": {"sg-a", "sg-b", "sg-c"}})
	a, b, c := connect(t, "sg-a"), connect(t, "sg-b"), connect(t, "sg-c")
	startGroup(a, t, "sg1", "sg-g")
	a.read(t, "group_call_state")
	joinGroup(b, t, "sg1")
	b.read(t, "group_call_state")
	a.read(t, "group_call_joined")

	send := func(from *testClient, to, content string) {
		from.send(t, map[string]interface{}{"type": "group_call_signal", "call_id": "sg1", "receiver_id": to, "content": content})
	}
	send(b, "sg-a", "sealed-offer")
	if got := a.read(t, "group_call_signal"); got["sender_id"] != "sg-b" || got["content"] != "sealed-offer" || got["call_id"] != "sg1" {
		t.Errorf("a received %v", got)
	}
	send(a, "sg-b", strings.Repeat("S", 20000)) // an SDP is larger than a chat message
	if got := b.read(t, "group_call_signal"); len(got["content"].(string)) != 20000 {
		t.Errorf("a long message was cut: %d", len(got["content"].(string)))
	}

	// c is in the group but not in the call.
	send(a, "sg-c", "x")
	send(c, "sg-a", "x")
	send(a, "sg-a", "to myself")
	for name, m := range map[string]*testClient{"c": c, "a": a} {
		if got, ok := m.got("group_call_signal", 250*time.Millisecond); ok {
			t.Errorf("%s was sent something it shouldn't: %v", name, got)
		}
	}
}

func TestLeavingTellsTheOthersAndTheLastToLeaveEndsIt(t *testing.T) {
	groupWith(t, map[string][]string{"lv-g": {"lv-a", "lv-b", "lv-c"}})
	a, b, c := connect(t, "lv-a"), connect(t, "lv-b"), connect(t, "lv-c")
	startGroup(a, t, "lv1", "lv-g")
	a.read(t, "group_call_state")
	b.read(t, "group_call_ring")
	c.read(t, "group_call_ring")
	joinGroup(b, t, "lv1")
	b.read(t, "group_call_state")
	a.read(t, "group_call_joined")

	leaveGroup(b, t, "lv1")
	if got := a.read(t, "group_call_left"); got["sender_id"] != "lv-b" {
		t.Errorf("a was told %v", got)
	}
	leaveGroup(a, t, "lv1")
	// The call is over: everyone in the group, in the call or not, is told.
	for name, m := range map[string]*testClient{"a": a, "c": c} {
		if got := m.read(t, "group_call_ended"); got["call_id"] != "lv1" || got["group_id"] != "lv-g" {
			t.Errorf("%s was told %v", name, got)
		}
	}
	if groupCalls.lookup("lv1") != nil {
		t.Error("the call is still there")
	}
	// The group can have a new call now.
	startGroup(c, t, "lv2", "lv-g")
	c.read(t, "group_call_state")
}

func TestACallNobodyJoinsEnds(t *testing.T) {
	old := groupCallIdleTimeout
	groupCallIdleTimeout = 150 * time.Millisecond
	t.Cleanup(func() { groupCallIdleTimeout = old })
	groupWith(t, map[string][]string{"id-g": {"id-a", "id-b"}})
	a, b := connect(t, "id-a"), connect(t, "id-b")
	startGroup(a, t, "id1", "id-g")
	a.read(t, "group_call_state")
	b.read(t, "group_call_ring")
	if got := a.read(t, "group_call_ended"); got["call_id"] != "id1" {
		t.Errorf("a was told %v", got)
	}
	b.read(t, "group_call_ended")
}

func TestACallWithOnePersonLeftEndsAfterAWhile(t *testing.T) {
	old := groupCallIdleTimeout
	groupCallIdleTimeout = 200 * time.Millisecond
	t.Cleanup(func() { groupCallIdleTimeout = old })
	groupWith(t, map[string][]string{"ol-g": {"ol-a", "ol-b"}})
	a, b := connect(t, "ol-a"), connect(t, "ol-b")
	startGroup(a, t, "ol1", "ol-g")
	a.read(t, "group_call_state")
	b.read(t, "group_call_ring")
	joinGroup(b, t, "ol1")
	b.read(t, "group_call_state")
	a.read(t, "group_call_joined")

	leaveGroup(b, t, "ol1")
	a.read(t, "group_call_left")
	if groupCalls.lookup("ol1") == nil {
		t.Fatal("the call ended at once")
	}
	if got := a.read(t, "group_call_ended"); got["call_id"] != "ol1" {
		t.Errorf("a was told %v", got)
	}
}

func TestAnAnsweringPersonCanJoinWhileOneLeft(t *testing.T) {
	old := groupCallIdleTimeout
	groupCallIdleTimeout = 300 * time.Millisecond
	t.Cleanup(func() { groupCallIdleTimeout = old })
	groupWith(t, map[string][]string{"jw-g": {"jw-a", "jw-b", "jw-c"}})
	a, b, c := connect(t, "jw-a"), connect(t, "jw-b"), connect(t, "jw-c")
	startGroup(a, t, "jw1", "jw-g")
	a.read(t, "group_call_state")
	b.read(t, "group_call_ring")
	c.read(t, "group_call_ring")
	joinGroup(b, t, "jw1")
	b.read(t, "group_call_state")
	leaveGroup(b, t, "jw1")
	time.Sleep(100 * time.Millisecond)
	joinGroup(c, t, "jw1")
	c.read(t, "group_call_state")
	time.Sleep(400 * time.Millisecond)
	if groupCalls.lookup("jw1") == nil {
		t.Error("the call ended although someone joined in time")
	}
}

func TestADroppedConnectionLeavesTheCallUnlessItComesBack(t *testing.T) {
	setCallTimes(t, time.Minute, 250*time.Millisecond)
	groupWith(t, map[string][]string{"dp-g": {"dp-a", "dp-b", "dp-c"}})
	a, b, c := connect(t, "dp-a"), connect(t, "dp-b"), connect(t, "dp-c")
	startGroup(a, t, "dp1", "dp-g")
	a.read(t, "group_call_state")
	for _, m := range []*testClient{b, c} {
		m.read(t, "group_call_ring")
		joinGroup(m, t, "dp1")
		m.read(t, "group_call_state")
	}
	a.read(t, "group_call_joined")
	a.read(t, "group_call_joined")
	b.read(t, "group_call_joined")

	// b's phone drops and comes straight back: it keeps its place.
	_ = b.phone.Close()
	<-b.readDone
	b2 := connect(t, "dp-b")
	if got := b2.read(t, "group_call_state"); len(asStrings(got["participants"])) != 3 {
		t.Errorf("a returning phone was told %v", got)
	}
	time.Sleep(400 * time.Millisecond)
	if _, participants := groupCalls.snapshot(groupCalls.lookup("dp1")); len(participants) != 3 {
		t.Errorf("participants after a quick reconnect: %v", participants)
	}

	// c drops and doesn't come back: the others are told.
	_ = c.phone.Close()
	if got := a.read(t, "group_call_left"); got["sender_id"] != "dp-c" {
		t.Errorf("a was told %v", got)
	}
}

func TestSomeoneWhoComesOnlineLaterIsToldAboutTheCall(t *testing.T) {
	groupWith(t, map[string][]string{"lt-g": {"lt-a", "lt-b", "lt-late", "lt-other"}})
	a, b := connect(t, "lt-a"), connect(t, "lt-b")
	startGroup(a, t, "lt1", "lt-g")
	a.read(t, "group_call_state")
	b.read(t, "group_call_ring")

	late := connect(t, "lt-late")
	if got := late.read(t, "group_call_ring"); got["call_id"] != "lt1" || got["group_id"] != "lt-g" || got["sender_id"] != "lt-a" {
		t.Errorf("the late member was told %v", got)
	}
	// Someone outside the group isn't.
	groupWith(t, map[string][]string{"lt-g": {"lt-a", "lt-b"}})
	outsider := connect(t, "lt-outsider")
	if got, ok := outsider.got("group_call_ring", 250*time.Millisecond); ok {
		t.Errorf("an outsider was told %v", got)
	}
}

func TestACallInAGroupMakesYouBusyForOneToOneCalls(t *testing.T) {
	groupWith(t, map[string][]string{"bz-g": {"bz-a", "bz-b"}})
	friends(t, "bz-a", "bz-b", "bz-c")
	a, c := connect(t, "bz-a"), connect(t, "bz-c")
	startGroup(a, t, "bz1", "bz-g")
	a.read(t, "group_call_state")

	offer(c, t, "bz2", "bz-a", "x")
	c.read(t, "call_busy")

	// And you can't start a one-to-one call from inside a group call.
	offer(a, t, "bz3", "bz-c", "x")
	if got := a.read(t, "call_hangup"); got["reason"] != "unavailable" {
		t.Errorf("a 1:1 call from inside a group call: %v", got)
	}
}

func TestSomeoneInAOneToOneCallCannotStartOrJoinAGroupCall(t *testing.T) {
	groupWith(t, map[string][]string{"oz-g": {"oz-a", "oz-b", "oz-c"}})
	friends(t, "oz-a", "oz-b", "oz-c")
	a, b, c := connect(t, "oz-a"), connect(t, "oz-b"), connect(t, "oz-c")
	offer(b, t, "oz-1to1", "oz-c", "x")
	c.read(t, "call_offer")

	startGroup(a, t, "oz1", "oz-g")
	a.read(t, "group_call_state")
	// b is in a call, so isn't rung, and can't join.
	if got, ok := b.got("group_call_ring", 250*time.Millisecond); ok {
		t.Errorf("someone in a call was rung: %v", got)
	}
	joinGroup(b, t, "oz1")
	if got := b.read(t, "group_call_hangup"); got["reason"] != "busy" {
		t.Errorf("joining from a 1:1 call: %v", got)
	}
}

// pingsEventually waits for the pings sent so far to be exactly want: pushes
// are sent while the members are being rung, so give them a moment.
func pingsEventually(t *testing.T, pinged func() []string, want ...string) {
	t.Helper()
	var got []string
	for i := 0; i < 40; i++ {
		got = pinged()
		if strings.Join(got, ",") == strings.Join(want, ",") {
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Errorf("pings sent: %v, want %v", got, want)
}

func TestAMemberWhoseAppIsClosedIsWokenWithAPush(t *testing.T) {
	groupWith(t, map[string][]string{"pw-g": {"pw-a", "pw-b", "pw-away", "pw-nopush", "pw-blocked"}})
	setBlocks(t, [2]string{"pw-blocked", "pw-a"})
	pinged := withPush(t, "pw-b", "pw-away", "pw-blocked")
	a, b := connect(t, "pw-a"), connect(t, "pw-b")

	startGroup(a, t, "pw1", "pw-g")
	a.read(t, "group_call_state")
	b.read(t, "group_call_ring")
	// Only the member who is away and can be woken: not the one already rung,
	// the one with no way to be woken, or the one who blocked the starter.
	pingsEventually(t, pinged, "pw-away")
}

func TestAMemberWokenByAPushIsRungWhenTheyConnect(t *testing.T) {
	groupWith(t, map[string][]string{"pc-g": {"pc-a", "pc-away"}})
	withPush(t, "pc-away")
	a := connect(t, "pc-a")
	startGroup(a, t, "pc1", "pc-g")
	a.read(t, "group_call_state")

	away := connect(t, "pc-away") // the app opened from the notification
	if ring := away.read(t, "group_call_ring"); ring["call_id"] != "pc1" || ring["sender_id"] != "pc-a" {
		t.Errorf("the woken member was told %v", ring)
	}
}

func TestPendingGroupCall(t *testing.T) {
	ctx := context.Background()
	groupWith(t, map[string][]string{"pg-g": {"pg-a", "pg-away", "pg-blocker", "pg-busy"}})
	setBlocks(t, [2]string{"pg-blocker", "pg-a"})
	friends(t, "pg-busy", "pg-x")
	a := connect(t, "pg-a")
	busy, x := connect(t, "pg-busy"), connect(t, "pg-x")

	if _, _, _, ok := PendingGroupCall(ctx, "pg-away"); ok {
		t.Fatal("a call is pending before anyone started one")
	}

	startGroup(a, t, "pg1", "pg-g")
	a.read(t, "group_call_state")

	id, group, starter, ok := PendingGroupCall(ctx, "pg-away")
	if !ok || id != "pg1" || group != "pg-g" || starter != "pg-a" {
		t.Errorf("the member who is away was told %q %q %q %v", id, group, starter, ok)
	}
	for who, why := range map[string]string{
		"pg-a":       "the person in the call",
		"pg-outside": "someone who isn't in the group",
		"pg-blocker": "someone who blocked the starter",
	} {
		if _, _, _, ok := PendingGroupCall(ctx, who); ok {
			t.Errorf("%s was told of the call (%s)", who, why)
		}
	}
	// Someone busy in a one-to-one call isn't told either.
	offer(busy, t, "pg-1to1", "pg-x", "x")
	x.read(t, "call_offer")
	if _, _, _, ok := PendingGroupCall(ctx, "pg-busy"); ok {
		t.Error("someone in another call was told of the call")
	}

	// Once the call has ended there is nothing pending.
	leaveGroup(a, t, "pg1")
	a.read(t, "group_call_ended")
	if _, _, _, ok := PendingGroupCall(ctx, "pg-away"); ok {
		t.Error("an ended call is still pending")
	}
}
