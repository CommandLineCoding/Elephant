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

// Call signalling. The hub relays the messages that set up a 1:1 call and
// keeps just enough state to enforce who may call whom, one call per person,
// and timeouts. The SDP and ICE candidates in `content` are encrypted by the
// app with the Signal session, so the server never reads them.

// Limits on the size of a WebSocket message. SDP needs more room than chat.
const (
	maxSignalSize  = 64 << 10
	maxMessageSize = 4096
)

// How long a call may ring, and how long a dropped connection gets to come
// back before its call ends. Variables so tests can shorten them.
var (
	callRingTimeout = 60 * time.Second
	callDropGrace   = 30 * time.Second
)

// Reasons a call ended, sent in call_hangup.
const (
	reasonEnded        = "ended"
	reasonDeclined     = "declined"
	reasonTimeout      = "timeout"
	reasonUnavailable  = "unavailable"
	reasonDisconnected = "disconnected"

	// Said to the callee's other devices when one of them took the call, or
	// turned it down: they stop ringing, and it is not a missed call.
	reasonAnsweredElsewhere = "answered_elsewhere"
	reasonDeclinedElsewhere = "declined_elsewhere"
)

type call struct {
	id     string
	caller string
	callee string

	// callerDevice is the caller's device that placed the call. Everything
	// the callee's device sends about the call goes to that device only: the
	// caller's other devices know nothing of it.
	callerDevice int

	// calleeDevice is the callee's device that answered, 0 until then. After
	// it, the call is between the two devices, and the callee's other devices
	// are out of it.
	calleeDevice int

	answered bool
	// silent calls ring only for the caller: the callee has blocked them and
	// is never told. They end with a timeout like an unanswered call.
	silent bool

	// offers holds the offer sealed for each of the callee's devices that it
	// hasn't been sent to yet, because the device isn't connected: its app was
	// closed and has been woken with a push. A device's offer waits here until
	// it connects. ringing holds the devices it has been sent to.
	offers  map[int]string
	ringing map[int]bool

	// legacy is a call whose offer came as one sealed `content`, from an app
	// that doesn't know about several devices: it rings the callee's first
	// device, and the caller sends candidates before any answer, which wait in
	// queuedICE until the offer is delivered.
	legacy    bool
	queuedICE []string

	ringTimer *time.Timer
	dropTimer *time.Timer
}

// maxQueuedICE bounds the candidates kept for a callee who isn't connected yet.
const maxQueuedICE = 50

// hasPushEndpoint reports whether a user can be woken with a push, and
// notifyCall sends that push. Variables so tests can run without the push
// service and its database; read them through pushHooks, since tests replace
// them while the hub's goroutines run.
var (
	hasPushEndpoint = func(ctx context.Context, userID string) bool {
		targets, err := repository.NewPushRepository().ListByUser(ctx, userID)
		return err == nil && len(targets) > 0
	}
	notifyCall    = func(userID string) { Push.NotifyCall(userID) }
	pushHooksLock sync.RWMutex
)

func pushHooks() (func(context.Context, string) bool, func(string)) {
	pushHooksLock.RLock()
	defer pushHooksLock.RUnlock()
	return hasPushEndpoint, notifyCall
}

func (cl *call) has(userID string) bool {
	return strings.EqualFold(userID, cl.caller) || strings.EqualFold(userID, cl.callee)
}

type callTable struct {
	mu     sync.Mutex
	byID   map[string]*call
	byUser map[string]*call // lowercased user ID
}

var calls = &callTable{
	byID:   make(map[string]*call),
	byUser: make(map[string]*call),
}

func (t *callTable) forUser(userID string) *call {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.byUser[strings.ToLower(userID)]
}

// start records a new call, unless either person is already in one.
func (t *callTable) start(cl *call) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if _, ok := t.byID[cl.id]; ok {
		return false
	}
	if t.byUser[strings.ToLower(cl.caller)] != nil {
		return false
	}
	// A silent call doesn't involve the callee, so it doesn't make them busy.
	if !cl.silent && t.byUser[strings.ToLower(cl.callee)] != nil {
		return false
	}
	t.byID[cl.id] = cl
	t.byUser[strings.ToLower(cl.caller)] = cl
	if !cl.silent {
		t.byUser[strings.ToLower(cl.callee)] = cl
	}
	cl.ringTimer = time.AfterFunc(callRingTimeout, func() { t.ringTimedOut(cl) })
	return true
}

// lookup returns the call with this ID if userID is in it.
func (t *callTable) lookup(callID, userID string) *call {
	t.mu.Lock()
	defer t.mu.Unlock()
	cl := t.byID[callID]
	if cl == nil || !cl.has(userID) {
		return nil
	}
	return cl
}

// end removes the call and reports whether it was still going, so only one
// of several racing endings (hang up, timeout, drop) tells anyone.
func (t *callTable) end(cl *call) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.byID[cl.id] != cl {
		return false
	}
	delete(t.byID, cl.id)
	for _, id := range []string{cl.caller, cl.callee} {
		if t.byUser[strings.ToLower(id)] == cl {
			delete(t.byUser, strings.ToLower(id))
		}
	}
	cl.ringTimer.Stop()
	if cl.dropTimer != nil {
		cl.dropTimer.Stop()
	}
	return true
}

// answer marks the call as answered by one of the callee's devices, which has
// to be one it rang. It reports false if the call is already answered (the
// first device to answer wins), or if userID isn't the callee. The callee's
// other devices that were ringing are told to stop.
func (t *callTable) answer(cl *call, userID string, device int) bool {
	t.mu.Lock()
	if cl.answered || cl.silent || !strings.EqualFold(userID, cl.callee) || t.byID[cl.id] != cl || !cl.ringing[device] {
		t.mu.Unlock()
		return false
	}
	cl.answered = true
	cl.calleeDevice = device
	cl.ringTimer.Stop()
	others := cl.ringingExcept(device)
	// Devices that were closed and woken by a push haven't connected: wake them
	// once more, so they stop ringing (nothing is pending any more).
	waiting := len(cl.offers) > 0
	cl.offers = nil
	t.mu.Unlock()

	for _, d := range others {
		sendCallEventToDevice(cl.callee, d, "call_hangup", cl.id, "", 0, "", reasonAnsweredElsewhere)
	}
	if _, wake := pushHooks(); waiting && wake != nil {
		wake(cl.callee)
	}
	return true
}

// ringingExcept lists the callee's devices that were sent the offer, except
// one. The caller holds the table's lock.
func (cl *call) ringingExcept(device int) []int {
	var out []int
	for d := range cl.ringing {
		if d != device {
			out = append(out, d)
		}
	}
	return out
}

// toCaller sends the caller's device a call message from the callee's.
func (cl *call) toCaller(msgType, content, reason string) bool {
	return sendCallEventToDevice(cl.caller, cl.callerDevice, msgType, cl.id, cl.callee, cl.calleeDevice, content, reason)
}

// toCallee sends the callee's answering device a call message from the caller.
func (cl *call) toCallee(msgType, content, reason string) bool {
	return sendCallEventToDevice(cl.callee, cl.calleeDevice, msgType, cl.id, cl.caller, cl.callerDevice, content, reason)
}

func (t *callTable) ringTimedOut(cl *call) {
	t.mu.Lock()
	answered := cl.answered
	t.mu.Unlock()
	if answered || !t.end(cl) {
		return
	}
	sendCallEventToDevice(cl.caller, cl.callerDevice, "call_hangup", cl.id, "", 0, "", reasonTimeout)
	t.tellCallee(cl, reasonTimeout)
}

// tellCallee lets the callee know a call they haven't answered ended. If it
// never reached them (their app was closed), it's kept as a missed call for
// when they next connect.
func (t *callTable) tellCallee(cl *call, reason string) {
	if cl.silent {
		return
	}
	t.mu.Lock()
	delivered := len(cl.ringing) > 0
	t.mu.Unlock()
	if delivered {
		sendCallEvent(cl.callee, "call_hangup", cl.id, "", "", reason)
		return
	}
	missed.add(cl.callee, missedCall{id: cl.id, from: cl.caller, at: time.Now()})
	// Wake the app once more, so it stops ringing (there is nothing pending
	// any more) and can say who called. It is the same ping as for a message.
	if _, wake := pushHooks(); wake != nil {
		wake(cl.callee)
	}
}

// DeclineCall turns down the call ringing for userID without a WebSocket: the
// app, woken by a push, has no connection, and a Decline button on the call
// notification uses this. It reports whether a call was declined; only the
// callee of a call that is still ringing can. The caller is told, as for any
// decline.
func DeclineCall(userID, callID string) bool {
	cl := calls.lookup(callID, userID)
	if cl == nil || cl.answered || cl.silent || !strings.EqualFold(userID, cl.callee) || !calls.end(cl) {
		return false
	}
	sendCallEventToDevice(cl.caller, cl.callerDevice, "call_hangup", cl.id, userID, 0, "", reasonDeclined)
	// Any of their devices that is ringing stops: it is not a missed call.
	sendCallEvent(cl.callee, "call_hangup", cl.id, "", "", reasonDeclinedElsewhere)
	return true
}

// MissedCallInfo is a call userID didn't answer while their app was closed.
type MissedCallInfo struct {
	CallID   string
	CallerID string
	At       time.Time
}

// MissedCallsFor lists the calls userID missed that haven't been reported on a
// WebSocket yet, oldest first. It doesn't remove them: the app, once it
// connects, still logs them in the chat.
func MissedCallsFor(userID string) []MissedCallInfo {
	missed.mu.Lock()
	defer missed.mu.Unlock()
	var out []MissedCallInfo
	for _, c := range missed.fresh(missed.byUser[strings.ToLower(userID)]) {
		out = append(out, MissedCallInfo{CallID: c.id, CallerID: c.from, At: c.at})
	}
	return out
}

// deliverTo sends one of the callee's devices its offer, and the candidates
// queued with it (for a call from an app that sends them early). It reports
// whether they were sent; they're sent only once.
func (t *callTable) deliverTo(cl *call, device int) bool {
	t.mu.Lock()
	offer, ok := cl.offers[device]
	if !ok || cl.answered || t.byID[cl.id] != cl {
		t.mu.Unlock()
		return false
	}
	delete(cl.offers, device)
	cl.ringing[device] = true
	ice := cl.queuedICE
	cl.queuedICE = nil
	t.mu.Unlock()

	if !sendCallEventToDevice(cl.callee, device, "call_offer", cl.id, cl.caller, cl.callerDevice, offer, "") {
		// Gone again before it arrived; keep it for the next connection.
		t.mu.Lock()
		delete(cl.ringing, device)
		cl.offers[device] = offer
		cl.queuedICE = append(ice, cl.queuedICE...)
		t.mu.Unlock()
		return false
	}
	for _, c := range ice {
		sendCallEventToDevice(cl.callee, device, "call_ice", cl.id, cl.caller, cl.callerDevice, c, "")
	}
	return true
}

// deliverAll sends every callee device that is connected its offer, and
// reports how many it reached.
func (t *callTable) deliverAll(cl *call) int {
	t.mu.Lock()
	devices := make([]int, 0, len(cl.offers))
	for d := range cl.offers {
		devices = append(devices, d)
	}
	t.mu.Unlock()
	reached := 0
	for _, d := range devices {
		if t.deliverTo(cl, d) {
			reached++
		}
	}
	return reached
}

// relayICE passes on a candidate. Once the call is answered it is between the
// two devices that are in it, and a candidate from any other device is
// ignored. Before the answer, only an app that doesn't know about several
// devices sends the caller's candidates: they go to the devices ringing, or
// wait until one is.
func (t *callTable) relayICE(cl *call, c *WSClient, candidate string) {
	t.mu.Lock()
	answered := cl.answered
	fromCaller := strings.EqualFold(c.UserID, cl.caller)
	if fromCaller && c.Device != cl.callerDevice {
		t.mu.Unlock()
		return
	}
	if !fromCaller && (!answered || c.Device != cl.calleeDevice) {
		t.mu.Unlock()
		return
	}
	if fromCaller && !answered {
		if !cl.legacy {
			t.mu.Unlock()
			return
		}
		if len(cl.ringing) == 0 {
			if len(cl.queuedICE) < maxQueuedICE {
				cl.queuedICE = append(cl.queuedICE, candidate)
			}
			t.mu.Unlock()
			return
		}
		devices := cl.ringingExcept(0)
		t.mu.Unlock()
		for _, d := range devices {
			sendCallEventToDevice(cl.callee, d, "call_ice", cl.id, cl.caller, cl.callerDevice, candidate, "")
		}
		return
	}
	t.mu.Unlock()
	if fromCaller {
		cl.toCallee("call_ice", candidate, "")
	} else {
		cl.toCaller("call_ice", candidate, "")
	}
}

// connected is called when one of a user's devices connects its WebSocket. A
// call that has been waiting for that device rings now, and calls they
// missed while away are reported.
func (t *callTable) connected(userID string, device int) {
	if cl := t.forUser(userID); cl != nil && strings.EqualFold(userID, cl.callee) {
		t.deliverTo(cl, device)
	}
	for _, m := range missed.take(userID) {
		b, _ := json.Marshal(map[string]string{
			"type":      "call_missed",
			"call_id":   m.id,
			"sender_id": m.from,
			"at":        m.at.UTC().Format(time.RFC3339),
		})
		Hub.sendToUser(userID, b)
	}
}

// PendingCall returns the call ringing for userID, if any: the app asks when
// a push wakes it, to show who is calling.
func PendingCall(userID string) (callID, callerID string, ok bool) {
	cl := calls.forUser(userID)
	if cl == nil || cl.silent || !strings.EqualFold(userID, cl.callee) {
		return "", "", false
	}
	calls.mu.Lock()
	defer calls.mu.Unlock()
	if cl.answered || calls.byID[cl.id] != cl {
		return "", "", false
	}
	return cl.id, cl.caller, true
}

// missedCall is a call that rang out, or was given up, before the callee's
// app connected.
type missedCall struct {
	id   string
	from string
	at   time.Time
}

// Missed calls are kept in memory, at most maxMissedCalls per person for
// missedCallTTL, until they next connect. A server restart forgets them.
const (
	maxMissedCalls = 20
	missedCallTTL  = 24 * time.Hour
)

type missedCalls struct {
	mu     sync.Mutex
	byUser map[string][]missedCall
}

var missed = &missedCalls{byUser: make(map[string][]missedCall)}

func (m *missedCalls) add(userID string, c missedCall) {
	m.mu.Lock()
	defer m.mu.Unlock()
	id := strings.ToLower(userID)
	list := append(m.fresh(m.byUser[id]), c)
	if len(list) > maxMissedCalls {
		list = list[len(list)-maxMissedCalls:]
	}
	m.byUser[id] = list
}

func (m *missedCalls) take(userID string) []missedCall {
	m.mu.Lock()
	defer m.mu.Unlock()
	id := strings.ToLower(userID)
	list := m.fresh(m.byUser[id])
	delete(m.byUser, id)
	return list
}

// fresh drops calls older than missedCallTTL. The caller holds m.mu.
func (m *missedCalls) fresh(list []missedCall) []missedCall {
	out := list[:0:0]
	for _, c := range list {
		if time.Since(c.at) < missedCallTTL {
			out = append(out, c)
		}
	}
	return out
}

// dropped is called when one of a user's devices loses its connection. It
// matters only to a device that is in the call: the caller's, or the callee's
// that answered; before the answer, to a callee only once none of their devices
// is left. A call that hasn't been answered ends at once. An answered one is
// given callDropGrace to reconnect, since a phone switching networks drops its
// WebSocket while the call's audio, which doesn't go through the server, may
// carry on.
func (t *callTable) dropped(userID string, device int) {
	cl := t.forUser(userID)
	if cl == nil {
		return
	}
	isCaller := strings.EqualFold(userID, cl.caller)
	if cl.silent {
		// The callee doesn't know about this call, and the caller mustn't
		// learn anything about the callee from it.
		if isCaller && device == cl.callerDevice {
			t.end(cl)
		}
		return
	}

	t.mu.Lock()
	answered := cl.answered
	involved := false
	switch {
	case isCaller:
		involved = device == cl.callerDevice
	case answered:
		involved = device == cl.calleeDevice
	default:
		involved = !Hub.IsOnline(userID)
	}
	if !involved {
		t.mu.Unlock()
		return
	}
	if answered {
		if cl.dropTimer != nil {
			cl.dropTimer.Stop()
		}
		cl.dropTimer = time.AfterFunc(callDropGrace, func() {
			if Hub.clientFor(userID, device) != nil || !t.end(cl) {
				return
			}
			if isCaller {
				cl.toCallee("call_hangup", "", reasonDisconnected)
			} else {
				cl.toCaller("call_hangup", "", reasonDisconnected)
			}
		})
	}
	t.mu.Unlock()

	if !answered && t.end(cl) {
		if isCaller {
			t.tellCallee(cl, reasonDisconnected)
		} else {
			sendCallEventToDevice(cl.caller, cl.callerDevice, "call_hangup", cl.id, "", 0, "", reasonDisconnected)
		}
	}
}

func sendCallEvent(to, msgType, callID, from, content, reason string) bool {
	return Hub.sendToUser(to, callFrame(msgType, callID, from, 0, content, reason))
}

// sendCallEventToDevice sends one device of the user a call message. fromDevice
// is the sender's device, which the receiver needs to open what was sealed by
// that device's session; it is left out when 0.
func sendCallEventToDevice(to string, device int, msgType, callID, from string, fromDevice int, content, reason string) bool {
	if device == 0 {
		return Hub.sendToUser(to, callFrame(msgType, callID, from, fromDevice, content, reason))
	}
	return Hub.sendToDevice(to, device, callFrame(msgType, callID, from, fromDevice, content, reason))
}

func callFrame(msgType, callID, from string, fromDevice int, content, reason string) []byte {
	msg := map[string]interface{}{"type": msgType, "call_id": callID}
	if from != "" {
		msg["sender_id"] = from
	}
	if fromDevice > 0 {
		msg["sender_device"] = fromDevice
	}
	if content != "" {
		msg["content"] = content
	}
	if reason != "" {
		msg["reason"] = reason
	}
	b, _ := json.Marshal(msg)
	return b
}

// isCallSignal reports whether a message type may use the larger size limit.
func isCallSignal(msgType string) bool {
	switch msgType {
	case "call_offer", "call_answer", "call_ice", "call_update", "group_call_signal":
		return true
	}
	return false
}

// handleCallMessage relays one call message from c. It reports false if the
// message isn't about calls.
func handleCallMessage(c *WSClient, in models.WSMessage) bool {
	if isGroupCallMessage(in.Type) {
		return handleGroupCallMessage(c, in)
	}
	switch in.Type {
	case "call_offer":
		startCall(c, in)
	case "call_ring":
		cl := calls.lookup(in.CallID, c.UserID)
		if cl != nil && !cl.silent && calls.mayRing(cl, c) {
			cl.toCallerFrom(c.Device, "call_ring", "", "")
		}
	case "call_answer":
		if cl := calls.lookup(in.CallID, c.UserID); cl != nil && calls.answer(cl, c.UserID, c.Device) {
			cl.toCaller("call_answer", in.Content, "")
		}
	case "call_ice":
		if cl := calls.lookup(in.CallID, c.UserID); cl != nil && !cl.silent {
			calls.relayICE(cl, c, in.Content)
		}
	case "call_update":
		// A change to a call that is going, such as adding video: an offer or
		// an answer, from either person, passed to the other. Sealed like the
		// offer, so the server can't tell which it is or what it changes. Only
		// once the call is answered, and only between the two devices in it.
		cl := calls.lookup(in.CallID, c.UserID)
		if cl == nil {
			return true
		}
		// A call someone has blocked is never answered, so is never updated.
		calls.mu.Lock()
		answered := cl.answered
		calls.mu.Unlock()
		if !answered {
			return true
		}
		switch {
		case strings.EqualFold(c.UserID, cl.caller) && c.Device == cl.callerDevice:
			cl.toCallee("call_update", in.Content, "")
		case strings.EqualFold(c.UserID, cl.callee) && c.Device == cl.calleeDevice:
			cl.toCaller("call_update", in.Content, "")
		}
	case "call_hangup":
		cl := calls.lookup(in.CallID, c.UserID)
		if cl == nil || !calls.mayHangUp(cl, c) || !calls.end(cl) {
			return true
		}
		fromCaller := strings.EqualFold(c.UserID, cl.caller)
		reason := reasonEnded
		if in.Reason == reasonDeclined && !cl.answered && !fromCaller {
			reason = reasonDeclined
		}
		switch {
		case fromCaller && !cl.answered:
			calls.tellCallee(cl, reason)
		case cl.silent:
		case fromCaller:
			cl.toCallee("call_hangup", "", reason)
		default:
			// The callee's device that answered, or turned the call down. If
			// it turned it down, the callee's other devices stop ringing, and it
			// isn't a missed call for them.
			sendCallEventToDevice(cl.caller, cl.callerDevice, "call_hangup", cl.id, c.UserID, c.Device, "", reason)
			if !cl.answered {
				calls.mu.Lock()
				others := cl.ringingExcept(c.Device)
				calls.mu.Unlock()
				for _, d := range others {
					sendCallEventToDevice(cl.callee, d, "call_hangup", cl.id, "", 0, "", reasonDeclinedElsewhere)
				}
			}
		}
	default:
		return false
	}
	return true
}

// mayRing reports whether c is one of the callee's devices the offer was sent
// to, and the call is still ringing.
func (t *callTable) mayRing(cl *call, c *WSClient) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return !cl.answered && strings.EqualFold(c.UserID, cl.callee) && cl.ringing[c.Device]
}

// mayHangUp reports whether c is a device that may end the call: the caller's
// that placed it; the callee's that answered; or, while it rings, one of the
// callee's devices that it rang (turning it down).
func (t *callTable) mayHangUp(cl *call, c *WSClient) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if strings.EqualFold(c.UserID, cl.caller) {
		return c.Device == cl.callerDevice
	}
	if cl.answered {
		return c.Device == cl.calleeDevice
	}
	return cl.ringing[c.Device]
}

// toCallerFrom sends the caller's device a message from one of the callee's
// devices, such as that it is ringing, before any of them has answered.
func (cl *call) toCallerFrom(device int, msgType, content, reason string) bool {
	return sendCallEventToDevice(cl.caller, cl.callerDevice, msgType, cl.id, cl.callee, device, content, reason)
}

func startCall(c *WSClient, in models.WSMessage) {
	callee := in.ReceiverID
	unavailable := func() {
		sendCallEventToDevice(c.UserID, c.Device, "call_hangup", in.CallID, "", 0, "", reasonUnavailable)
	}

	if in.CallID == "" || len(in.CallID) > 64 || callee == "" || strings.EqualFold(callee, c.UserID) {
		unavailable()
		return
	}
	// Only people who share a chat or a group, and not someone you've blocked.
	ctx := context.Background()
	if !Hub.canSeeStatus(c, callee) || blockedBy(ctx, c.UserID, callee) {
		unavailable()
		return
	}
	if inAnyCall(c.UserID) {
		unavailable()
		return
	}

	cl := &call{
		id: in.CallID, caller: c.UserID, callee: callee, callerDevice: c.Device,
		offers: map[int]string{}, ringing: map[int]bool{},
	}

	// If the callee has blocked the caller, it rings for the caller only and
	// times out, so they can't tell they were blocked.
	if blockedBy(ctx, callee, c.UserID) {
		cl.silent = true
		if !calls.start(cl) {
			unavailable()
		}
		return
	}
	if inAnyCall(callee) {
		sendCallEventToDevice(c.UserID, c.Device, "call_busy", in.CallID, callee, 0, "", "")
		return
	}
	// The offer comes sealed once for each of the callee's devices. An app that
	// doesn't know about several devices sends one, for their first.
	for _, cp := range in.Copies {
		if strings.EqualFold(cp.UserID, callee) && cp.Device >= 1 && cp.Content != "" {
			cl.offers[cp.Device] = cp.Content
		}
	}
	if len(cl.offers) == 0 {
		if in.Content == "" {
			unavailable()
			return
		}
		cl.legacy = true
		cl.offers[1] = in.Content
	}
	// A callee whose app is closed is woken with a push, and the call rings
	// for them once they connect. Without a way to wake them, it can't ring.
	canPush, wake := pushHooks()
	online, offline := 0, 0
	for d := range cl.offers {
		if Hub.clientFor(callee, d) != nil {
			online++
		} else {
			offline++
		}
	}
	if online == 0 && !canPush(ctx, callee) {
		unavailable()
		return
	}
	if !calls.start(cl) {
		unavailable()
		return
	}
	if online == 0 {
		wake(callee)
		return
	}
	if calls.deliverAll(cl) == 0 {
		calls.end(cl)
		unavailable()
		return
	}
	// Devices that were closed ring when they connect, woken by a push.
	if offline > 0 && canPush(ctx, callee) {
		wake(callee)
	}
}
