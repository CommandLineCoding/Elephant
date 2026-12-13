package services

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"time"

	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
)

// Group voice calls. Up to maxGroupCallParticipants people in one group talk
// together, each phone connected to each of the others (a mesh), so the audio
// never goes through the server. The server relays the setup messages and
// tracks who is in the call. Every offer, answer and ICE candidate is
// encrypted by the apps with the Signal session between the two phones, as in
// a one-to-one call, so the server can't read any of it.

const maxGroupCallParticipants = 4

// groupCallIdleTimeout is how long a call with one person in it waits for
// someone to join before it ends. A variable so tests can shorten it.
var groupCallIdleTimeout = 60 * time.Second

// Reasons a group call message was refused, sent in group_call_hangup.
const (
	groupCallUnavailable = "unavailable"
	groupCallFull        = "full"
	groupCallBusy        = "busy"
)

// groupMemberIDs returns the members of a group. A variable so tests can run
// the hub without a database.
var (
	groupMemberIDs = func(ctx context.Context, groupID string) ([]string, error) {
		return repository.NewGroupRepository().GetGroupMembers(ctx, groupID)
	}
	groupMembersLock sync.RWMutex
)

func membersOfGroup(ctx context.Context, groupID string) ([]string, error) {
	groupMembersLock.RLock()
	lookup := groupMemberIDs
	groupMembersLock.RUnlock()
	return lookup(ctx, groupID)
}

type groupCall struct {
	id           string
	groupID      string
	participants []string // lowercase user IDs, in the order they joined

	idleTimer  *time.Timer
	dropTimers map[string]*time.Timer
}

func (g *groupCall) has(userID string) bool {
	id := strings.ToLower(userID)
	for _, p := range g.participants {
		if p == id {
			return true
		}
	}
	return false
}

type groupCallTable struct {
	mu      sync.Mutex
	byID    map[string]*groupCall
	byGroup map[string]*groupCall // lowercased group ID
	byUser  map[string]*groupCall // lowercased user ID
}

var groupCalls = &groupCallTable{
	byID:    make(map[string]*groupCall),
	byGroup: make(map[string]*groupCall),
	byUser:  make(map[string]*groupCall),
}

func (t *groupCallTable) forUser(userID string) *groupCall {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.byUser[strings.ToLower(userID)]
}

func (t *groupCallTable) lookup(callID string) *groupCall {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.byID[callID]
}

// snapshot copies a call's state so it can be read without the lock.
func (t *groupCallTable) snapshot(g *groupCall) (groupID string, participants []string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	return g.groupID, append([]string(nil), g.participants...)
}

// busy reports whether userID is in a one-to-one call or a group call.
func inAnyCall(userID string) bool {
	return calls.forUser(userID) != nil || groupCalls.forUser(userID) != nil
}

func sendGroupCallEvent(to string, event map[string]interface{}) bool {
	b, _ := json.Marshal(event)
	return Hub.sendToUser(to, b)
}

// refuseGroupCall tells userID their group call message didn't work.
func refuseGroupCall(userID, callID, reason string) {
	sendGroupCallEvent(userID, map[string]interface{}{
		"type": "group_call_hangup", "call_id": callID, "reason": reason,
	})
}

// canJoinWith reports whether userID may be in a call with all of others:
// nobody in it has blocked them, or been blocked by them.
func canJoinWith(ctx context.Context, userID string, others []string) bool {
	for _, o := range others {
		if blockedBy(ctx, o, userID) || blockedBy(ctx, userID, o) {
			return false
		}
	}
	return true
}

func isMember(ctx context.Context, groupID, userID string) ([]string, bool) {
	members, err := membersOfGroup(ctx, groupID)
	if err != nil {
		return nil, false
	}
	for _, m := range members {
		if strings.EqualFold(m, userID) {
			return members, true
		}
	}
	return members, false
}

// startGroupCall starts a call in a group and rings its other members.
func startGroupCall(c *WSClient, in models.WSMessage) {
	ctx := context.Background()
	if in.CallID == "" || len(in.CallID) > 64 || in.GroupID == "" {
		refuseGroupCall(c.UserID, in.CallID, groupCallUnavailable)
		return
	}
	members, ok := isMember(ctx, in.GroupID, c.UserID)
	if !ok {
		refuseGroupCall(c.UserID, in.CallID, groupCallUnavailable)
		return
	}
	if inAnyCall(c.UserID) {
		refuseGroupCall(c.UserID, in.CallID, groupCallBusy)
		return
	}

	g := &groupCall{
		id:           in.CallID,
		groupID:      in.GroupID,
		participants: []string{strings.ToLower(c.UserID)},
		dropTimers:   map[string]*time.Timer{},
	}
	groupCalls.mu.Lock()
	if groupCalls.byID[g.id] != nil || groupCalls.byGroup[strings.ToLower(g.groupID)] != nil {
		groupCalls.mu.Unlock()
		refuseGroupCall(c.UserID, in.CallID, groupCallBusy)
		return
	}
	groupCalls.byID[g.id] = g
	groupCalls.byGroup[strings.ToLower(g.groupID)] = g
	groupCalls.byUser[strings.ToLower(c.UserID)] = g
	g.idleTimer = time.AfterFunc(groupCallIdleTimeout, func() { groupCalls.idleExpired(g) })
	groupCalls.mu.Unlock()

	sendGroupCallState(c.UserID, g)
	// Ring the members who are connected, aren't busy and haven't blocked, or
	// been blocked by, the person starting it. A member whose app is closed is
	// woken with a push instead: it rings once they connect, as for a member
	// who comes online later (see connected).
	canPush, wake := pushHooks()
	for _, m := range members {
		if strings.EqualFold(m, c.UserID) || inAnyCall(m) {
			continue
		}
		if blockedBy(ctx, m, c.UserID) || blockedBy(ctx, c.UserID, m) {
			continue
		}
		if !Hub.IsOnline(m) {
			if canPush(ctx, m) {
				wake(m)
			}
			continue
		}
		sendGroupCallEvent(m, map[string]interface{}{
			"type": "group_call_ring", "call_id": g.id, "group_id": g.groupID, "sender_id": c.UserID,
		})
	}
}

// sendGroupCallState tells userID who is in the call.
func sendGroupCallState(userID string, g *groupCall) {
	groupID, participants := groupCalls.snapshot(g)
	sendGroupCallEvent(userID, map[string]interface{}{
		"type": "group_call_state", "call_id": g.id, "group_id": groupID, "participants": participants,
	})
}

// joinGroupCall adds the sender to a call in one of their groups.
func joinGroupCall(c *WSClient, in models.WSMessage) {
	ctx := context.Background()
	g := groupCalls.lookup(in.CallID)
	if g == nil {
		refuseGroupCall(c.UserID, in.CallID, groupCallUnavailable)
		return
	}
	if _, ok := isMember(ctx, g.groupID, c.UserID); !ok {
		refuseGroupCall(c.UserID, in.CallID, groupCallUnavailable)
		return
	}
	user := strings.ToLower(c.UserID)

	groupCalls.mu.Lock()
	if g.has(user) {
		// A phone coming back: keep its place and tell it where things stand.
		if t := g.dropTimers[user]; t != nil {
			t.Stop()
			delete(g.dropTimers, user)
		}
		groupCalls.mu.Unlock()
		sendGroupCallState(c.UserID, g)
		return
	}
	existing := append([]string(nil), g.participants...)
	other := groupCalls.byUser[user]
	groupCalls.mu.Unlock()

	if other != nil || calls.forUser(c.UserID) != nil {
		refuseGroupCall(c.UserID, g.id, groupCallBusy)
		return
	}
	if !canJoinWith(ctx, c.UserID, existing) {
		refuseGroupCall(c.UserID, g.id, groupCallUnavailable)
		return
	}

	groupCalls.mu.Lock()
	// Decided under the lock, so two people can't take the last place.
	if groupCalls.byID[g.id] != g || groupCalls.byUser[user] != nil {
		groupCalls.mu.Unlock()
		refuseGroupCall(c.UserID, g.id, groupCallBusy)
		return
	}
	if len(g.participants) >= maxGroupCallParticipants {
		groupCalls.mu.Unlock()
		refuseGroupCall(c.UserID, g.id, groupCallFull)
		return
	}
	g.participants = append(g.participants, user)
	groupCalls.byUser[user] = g
	if g.idleTimer != nil {
		g.idleTimer.Stop()
		g.idleTimer = nil
	}
	groupCalls.mu.Unlock()

	sendGroupCallState(c.UserID, g)
	for _, p := range existing {
		sendGroupCallEvent(p, map[string]interface{}{
			"type": "group_call_joined", "call_id": g.id, "sender_id": user,
		})
	}
}

// leave removes userID from the call. It reports whether they were in it, and
// whether the call is now over.
func (t *groupCallTable) leave(g *groupCall, userID string) (was, over bool, remaining []string) {
	user := strings.ToLower(userID)
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.byID[g.id] != g || !g.has(user) {
		return false, false, nil
	}
	kept := g.participants[:0:0]
	for _, p := range g.participants {
		if p != user {
			kept = append(kept, p)
		}
	}
	g.participants = kept
	delete(t.byUser, user)
	if tm := g.dropTimers[user]; tm != nil {
		tm.Stop()
		delete(g.dropTimers, user)
	}
	switch len(kept) {
	case 0:
		t.finishLocked(g)
		return true, true, nil
	case 1:
		// One person alone: give someone a minute to join, then end it.
		if g.idleTimer != nil {
			g.idleTimer.Stop()
		}
		g.idleTimer = time.AfterFunc(groupCallIdleTimeout, func() { t.idleExpired(g) })
	}
	return true, false, append([]string(nil), kept...)
}

// finishLocked removes a finished call. The caller holds t.mu.
func (t *groupCallTable) finishLocked(g *groupCall) {
	delete(t.byID, g.id)
	if t.byGroup[strings.ToLower(g.groupID)] == g {
		delete(t.byGroup, strings.ToLower(g.groupID))
	}
	for _, p := range g.participants {
		if t.byUser[p] == g {
			delete(t.byUser, p)
		}
	}
	if g.idleTimer != nil {
		g.idleTimer.Stop()
	}
	for _, tm := range g.dropTimers {
		tm.Stop()
	}
}

// idleExpired ends a call that only one person is in and nobody joined.
func (t *groupCallTable) idleExpired(g *groupCall) {
	t.mu.Lock()
	if t.byID[g.id] != g || len(g.participants) > 1 {
		t.mu.Unlock()
		return
	}
	left := append([]string(nil), g.participants...)
	t.finishLocked(g)
	t.mu.Unlock()
	announceGroupCallEnded(g, left)
}

// announceGroupCallEnded tells the people who were in it, and the group's
// other members (so a ring stops), that the call is over.
func announceGroupCallEnded(g *groupCall, participants []string) {
	event := map[string]interface{}{"type": "group_call_ended", "call_id": g.id, "group_id": g.groupID}
	told := map[string]bool{}
	for _, p := range participants {
		told[p] = true
		sendGroupCallEvent(p, event)
	}
	if members, err := membersOfGroup(context.Background(), g.groupID); err == nil {
		for _, m := range members {
			if !told[strings.ToLower(m)] {
				sendGroupCallEvent(m, event)
			}
		}
	}
}

// leaveGroupCall is the sender leaving a call.
func leaveGroupCall(c *WSClient, in models.WSMessage) {
	g := groupCalls.lookup(in.CallID)
	if g == nil {
		return
	}
	removeFromGroupCall(g, c.UserID)
}

func removeFromGroupCall(g *groupCall, userID string) {
	was, over, remaining := groupCalls.leave(g, userID)
	if !was {
		return
	}
	if over {
		announceGroupCallEnded(g, nil)
		return
	}
	for _, p := range remaining {
		sendGroupCallEvent(p, map[string]interface{}{
			"type": "group_call_left", "call_id": g.id, "sender_id": strings.ToLower(userID),
		})
	}
}

// relayGroupCallSignal passes an encrypted setup message between two people
// in the same call.
func relayGroupCallSignal(c *WSClient, in models.WSMessage) {
	g := groupCalls.lookup(in.CallID)
	if g == nil || in.ReceiverID == "" || strings.EqualFold(in.ReceiverID, c.UserID) {
		return
	}
	groupCalls.mu.Lock()
	ok := g.has(c.UserID) && g.has(in.ReceiverID)
	groupCalls.mu.Unlock()
	if !ok {
		return
	}
	sendGroupCallEvent(in.ReceiverID, map[string]interface{}{
		"type": "group_call_signal", "call_id": g.id, "sender_id": strings.ToLower(c.UserID), "content": in.Content,
	})
}

// dropped is called when a user's last connection closes. They get
// callDropGrace to come back before they leave the call.
func (t *groupCallTable) dropped(userID string) {
	g := t.forUser(userID)
	if g == nil {
		return
	}
	user := strings.ToLower(userID)
	t.mu.Lock()
	if old := g.dropTimers[user]; old != nil {
		old.Stop()
	}
	g.dropTimers[user] = time.AfterFunc(callDropGrace, func() {
		if Hub.IsOnline(user) {
			return
		}
		removeFromGroupCall(g, user)
	})
	t.mu.Unlock()
}

// connected is called when a user's WebSocket connects. A phone that was in a
// call is told where it stands, and every active call in the user's groups
// rings, so they can join one that started while they were away.
func (t *groupCallTable) connected(userID string) {
	user := strings.ToLower(userID)
	t.mu.Lock()
	active := make([]*groupCall, 0, len(t.byID))
	for _, g := range t.byID {
		active = append(active, g)
	}
	t.mu.Unlock()

	for _, g := range active {
		if g.has(user) {
			t.mu.Lock()
			if tm := g.dropTimers[user]; tm != nil {
				tm.Stop()
				delete(g.dropTimers, user)
			}
			t.mu.Unlock()
			sendGroupCallState(user, g)
			continue
		}
		if _, ok := isMember(context.Background(), g.groupID, user); !ok {
			continue
		}
		groupID, participants := t.snapshot(g)
		if len(participants) == 0 || blockedAny(context.Background(), user, participants) {
			continue
		}
		sendGroupCallEvent(user, map[string]interface{}{
			"type": "group_call_ring", "call_id": g.id, "group_id": groupID, "sender_id": participants[0],
		})
	}
}

// blockedAny reports whether userID and anyone in others have blocked each
// other, in either direction.
func blockedAny(ctx context.Context, userID string, others []string) bool {
	return !canJoinWith(ctx, userID, others)
}

// isGroupCallMessage reports whether a message type belongs to group calls.
func isGroupCallMessage(msgType string) bool {
	switch msgType {
	case "group_call_start", "group_call_join", "group_call_leave", "group_call_signal":
		return true
	}
	return false
}

// handleGroupCallMessage handles one group call message from c.
func handleGroupCallMessage(c *WSClient, in models.WSMessage) bool {
	switch in.Type {
	case "group_call_start":
		startGroupCall(c, in)
	case "group_call_join":
		joinGroupCall(c, in)
	case "group_call_leave":
		leaveGroupCall(c, in)
	case "group_call_signal":
		relayGroupCallSignal(c, in)
	default:
		return false
	}
	return true
}

// PendingGroupCall is the group call going in one of userID's groups that they
// could join, if any. The app asks when a push wakes it, to tell the person a
// call is going before it has connected. The call has to be one the person
// isn't in, isn't busy for, and hasn't a block against, as when they connect.
func PendingGroupCall(ctx context.Context, userID string) (callID, groupID, starterID string, ok bool) {
	user := strings.ToLower(userID)
	if inAnyCall(user) {
		return "", "", "", false
	}
	groupCalls.mu.Lock()
	active := make([]*groupCall, 0, len(groupCalls.byID))
	for _, g := range groupCalls.byID {
		active = append(active, g)
	}
	groupCalls.mu.Unlock()

	for _, g := range active {
		group, participants := groupCalls.snapshot(g)
		if len(participants) == 0 {
			continue
		}
		if _, member := isMember(ctx, group, user); !member {
			continue
		}
		if blockedAny(ctx, user, participants) {
			continue
		}
		return g.id, group, participants[0], true
	}
	return "", "", "", false
}
