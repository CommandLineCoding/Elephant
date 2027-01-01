package services

import (
	"context"
	"encoding/json"
	"log"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/gorilla/websocket"
)

// WSClient is one live WebSocket connection. Create it with NewWSClient.
//
// Send is never closed. A client is shut down by Close, which closes done and
// the connection, so a send that races with shutdown can't panic.
type WSClient struct {
	UserID string

	// SessionID is the signed-in device that opened this connection, or empty
	// if its token predates sessions.
	SessionID string

	// Device is the number of the account's device that opened this
	// connection (see user_devices.device_number). Every account has had one
	// device so far, which is device 1.
	Device int

	Conn *websocket.Conn
	Send chan []byte

	done      chan struct{}
	closeOnce sync.Once

	// The people this user may see the status of, cached for contactCacheTTL.
	contactsMu sync.Mutex
	contacts   map[string]struct{}
	contactsAt time.Time
}

func NewWSClient(userID string, conn *websocket.Conn) *WSClient {
	return &WSClient{
		UserID: userID,
		Device: 1,
		Conn:   conn,
		Send:   make(chan []byte, 256),
		done:   make(chan struct{}),
	}
}

// Close shuts the client down. It is safe to call more than once and from any
// goroutine. ReadPump notices the closed connection and unregisters the client.
func (c *WSClient) Close() {
	c.closeOnce.Do(func() {
		close(c.done)
		if c.Conn != nil {
			_ = c.Conn.Close()
		}
	})
}

// trySend queues a message without blocking, and drops it if the client is
// closed or its buffer is full.
func (c *WSClient) trySend(b []byte) {
	select {
	case <-c.done:
		return
	default:
	}
	select {
	case c.Send <- b:
	default:
	}
}

// enqueue queues a message without blocking and reports whether it was queued.
// A client whose buffer is full is too slow to keep up, so it is disconnected
// and will reconnect and resync.
func (c *WSClient) enqueue(b []byte) bool {
	select {
	case <-c.done:
		return false
	default:
	}
	select {
	case c.Send <- b:
		return true
	default:
		c.Close()
		return false
	}
}

// loader returns the contact lookup. It is read under the lock because tests
// replace it while the hub's goroutines are running.
func (h *WSHub) loader() contactLoader {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.contacts
}

// settingsOf returns a person's privacy settings. An error means they could
// not be loaded; callers then share nothing rather than guess.
func (h *WSHub) settingsOf(ctx context.Context, userID string) (repository.UserSettings, error) {
	h.mu.RLock()
	load := h.settings
	h.mu.RUnlock()
	if load == nil {
		return repository.DefaultUserSettings(), nil
	}
	return load(ctx, userID)
}

// contactCacheTTL is how long a connected user's contact list is reused to
// answer status requests. Presence changes are always sent using a fresh list.
var contactCacheTTL = 20 * time.Second

// contactClock tells the contact cache the time. Tests replace it to move
// time forward without sleeping.
var contactClock = time.Now

// contactLoader returns the users someone shares a conversation or group with.
type contactLoader func(ctx context.Context, userID string) ([]string, error)

func loadContactsFromDB(ctx context.Context, userID string) ([]string, error) {
	return repository.NewContactRepository().GetContactIDs(ctx, userID)
}

// settingsLoader returns what a person lets others see and do.
type settingsLoader func(ctx context.Context, userID string) (repository.UserSettings, error)

func loadSettingsFromDB(ctx context.Context, userID string) (repository.UserSettings, error) {
	// Tests that run the hub without a database have no settings to load.
	if config.DB == nil {
		return repository.DefaultUserSettings(), nil
	}
	return repository.NewUserSettingsRepository().Get(ctx, userID)
}

type WSHub struct {
	// clients holds each user's live connections: user (lower case) -> device
	// number -> connection. A device has at most one, and a new one replaces it.
	clients    map[string]map[int]*WSClient
	Register   chan *WSClient
	Unregister chan *WSClient
	mu         sync.RWMutex

	contacts contactLoader

	// settings is nil in tests that run the hub without a database; then
	// everyone has the default settings.
	settings settingsLoader
}

var Hub = &WSHub{
	clients:    make(map[string]map[int]*WSClient),
	Register:   make(chan *WSClient),
	Unregister: make(chan *WSClient),
	contacts:   loadContactsFromDB,
	settings:   loadSettingsFromDB,
}

// clientFor returns the connection of one of the user's devices, or nil if it
// is offline.
func (h *WSHub) clientFor(userID string, device int) *WSClient {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.clients[strings.ToLower(userID)][device]
}

// connectionsOf returns all of the user's live connections, one per device.
func (h *WSHub) connectionsOf(userID string) []*WSClient {
	h.mu.RLock()
	defer h.mu.RUnlock()
	devices := h.clients[strings.ToLower(userID)]
	out := make([]*WSClient, 0, len(devices))
	for _, c := range devices {
		out = append(out, c)
	}
	return out
}

// IsOnline reports whether the user has a live WebSocket on any device.
func (h *WSHub) IsOnline(userID string) bool {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return len(h.clients[strings.ToLower(userID)]) > 0
}

// sendToUser queues b on every device the user has connected. It never blocks,
// and reports whether it was queued on at least one of them.
func (h *WSHub) sendToUser(userID string, b []byte) bool {
	return enqueueAll(h.connectionsOf(userID), b)
}

// sendToOtherDevices queues b on each of the user's devices except one, which is
// how a message sent from a device reaches the account's other devices. It
// never blocks.
func (h *WSHub) sendToOtherDevices(userID string, except int, b []byte) {
	for _, c := range h.connectionsOf(userID) {
		if c.Device != except {
			c.enqueue(b)
		}
	}
}

// sendToDevice queues b for one device of the user, and reports whether that
// device had a live connection to queue it on.
func (h *WSHub) sendToDevice(userID string, device int, b []byte) bool {
	c := h.clientFor(userID, device)
	return c != nil && c.enqueue(b)
}

// enqueueAll queues b on each client and reports whether any accepted it.
func enqueueAll(clients []*WSClient, b []byte) bool {
	reached := false
	for _, c := range clients {
		if c.enqueue(b) {
			reached = true
		}
	}
	return reached
}

// sendToUsers queues b for every listed user except one. The recipients are
// collected under the lock and sent to after releasing it, and sending never
// blocks, so a slow client can't stall the hub. It returns the users who were
// not reached live, who may need a push notification instead.
func (h *WSHub) sendToUsers(userIDs []string, except string, b []byte) (missed []string) {
	type target struct {
		id string
		cs []*WSClient
	}

	h.mu.RLock()
	targets := make([]target, 0, len(userIDs))
	for _, id := range userIDs {
		if id == except {
			continue
		}
		devices := h.clients[strings.ToLower(id)]
		cs := make([]*WSClient, 0, len(devices))
		for _, c := range devices {
			cs = append(cs, c)
		}
		targets = append(targets, target{id: id, cs: cs})
	}
	h.mu.RUnlock()

	for _, t := range targets {
		if !enqueueAll(t.cs, b) {
			missed = append(missed, t.id)
		}
	}
	return missed
}

// broadcastStatus tells the user's contacts that they went online or offline.
// Nobody else hears about it, so a stranger can't watch when someone is
// around. If the contact list can't be loaded, nobody is told.
func (h *WSHub) broadcastStatus(userID string, online bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Someone who hides their status (from everyone, or from a contact in
	// particular) isn't announced to them, and nothing is sent if the settings
	// can't be loaded.
	settings, err := h.settingsOf(ctx, userID)
	if err != nil {
		log.Printf("Presence update skipped, couldn't load settings: %v", err)
		return
	}
	overrides, err := chatPrivacyForOwner(ctx, userID)
	if err != nil {
		log.Printf("Presence update skipped, couldn't load the chat settings: %v", err)
		return
	}

	contacts, err := h.loader()(ctx, userID)
	if err != nil {
		log.Printf("Presence update skipped, couldn't load contacts: %v", err)
		return
	}
	shown := make([]string, 0, len(contacts))
	for _, id := range contacts {
		effective := settings.OnlineStatus
		if o, ok := overrides[strings.ToLower(id)]; ok && o.OnlineStatus != nil {
			effective = *o.OnlineStatus
		}
		if effective != repository.AudienceNobody {
			shown = append(shown, id)
		}
	}
	contacts = shown

	msg := map[string]interface{}{
		"type":    "user_status",
		"user_id": userID,
		"online":  online,
	}
	bytes, _ := json.Marshal(msg)

	h.mu.RLock()
	targets := make([]*WSClient, 0, len(contacts))
	for _, id := range contacts {
		for _, c := range h.clients[strings.ToLower(id)] {
			if !strings.EqualFold(c.UserID, userID) {
				targets = append(targets, c)
			}
		}
	}
	h.mu.RUnlock()

	for _, c := range targets {
		c.trySend(bytes)
	}
}

// canSeeStatus reports whether viewer may see whether target is online: only
// people who share a conversation or a group. A failed lookup says no.
func (h *WSHub) canSeeStatus(viewer *WSClient, target string) bool {
	viewer.contactsMu.Lock()
	defer viewer.contactsMu.Unlock()

	if viewer.contacts == nil || contactClock().Sub(viewer.contactsAt) > contactCacheTTL {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		ids, err := h.loader()(ctx, viewer.UserID)
		if err != nil {
			log.Printf("Status request refused, couldn't load contacts: %v", err)
			return false
		}
		viewer.contacts = make(map[string]struct{}, len(ids))
		for _, id := range ids {
			viewer.contacts[strings.ToLower(id)] = struct{}{}
		}
		viewer.contactsAt = contactClock()
	}

	_, ok := viewer.contacts[strings.ToLower(target)]
	return ok
}

// statusVisible reports whether viewer may be told that target is online: it
// follows target's online-status setting. Nobody means no one; contacts means
// people who share a chat or a group; everyone means anyone who isn't blocked
// either way. Settings that can't be loaded mean no.
func (h *WSHub) statusVisible(viewer *WSClient, target string) bool {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	settings, err := h.settingsOf(ctx, target)
	if err != nil {
		log.Printf("Status request refused, couldn't load settings: %v", err)
		return false
	}
	// What target lets this viewer see: their setting for this person, if any.
	online, err := onlineFor(ctx, target, viewer.UserID, settings.OnlineStatus)
	if err != nil {
		log.Printf("Status request refused, couldn't load the chat's setting: %v", err)
		return false
	}
	switch online {
	case repository.AudienceNobody:
		return false
	case repository.AudienceEveryone:
		return !blockedBy(ctx, target, viewer.UserID) && !blockedBy(ctx, viewer.UserID, target)
	default:
		return h.canSeeStatus(viewer, target)
	}
}

func (h *WSHub) Run() {
	for {
		select {
		case client := <-h.Register:
			uid := strings.ToLower(client.UserID)

			h.mu.Lock()
			devices := h.clients[uid]
			firstDevice := len(devices) == 0
			if devices == nil {
				devices = make(map[int]*WSClient)
				h.clients[uid] = devices
			}
			old := devices[client.Device]
			devices[client.Device] = client
			h.mu.Unlock()

			// A reconnect (e.g. a phone switching networks) can arrive before
			// the old connection has noticed it's dead. The new one wins, but
			// only over the same device: another device stays connected.
			if old != nil && old != client {
				old.Close()
			} else if firstDevice || old == client {
				// Others are told they're online when the first device
				// connects, not each time another one does.
				go h.broadcastStatus(client.UserID, true)
			}
			// A call may be waiting for them (their app was woken by a push).
			go calls.connected(client.UserID, client.Device)
			go groupCalls.connected(client.UserID)

		case client := <-h.Unregister:
			uid := strings.ToLower(client.UserID)

			// Only remove the entry if it still belongs to this connection.
			// Otherwise the cleanup of an old connection would remove the
			// user's newer one and they would stop receiving messages.
			h.mu.Lock()
			current := h.clients[uid][client.Device] == client
			lastDevice := false
			if current {
				delete(h.clients[uid], client.Device)
				if len(h.clients[uid]) == 0 {
					delete(h.clients, uid)
					lastDevice = true
				}
			}
			h.mu.Unlock()

			client.Close()
			// A call ends when the device in it goes. The user is offline, and
			// their group calls end, only when the last device has gone.
			if current {
				go calls.dropped(client.UserID, client.Device)
			}
			if lastDevice {
				go h.broadcastStatus(client.UserID, false)
				go groupCalls.dropped(client.UserID)
			}
		}
	}
}

// Disconnect closes all of the user's live WebSockets, one per device.
// ReadPump then unregisters each client as usual.
func (h *WSHub) Disconnect(userID string) {
	for _, c := range h.connectionsOf(userID) {
		c.Close()
	}
}

// GroupUpdated tells the live members of a group that its details changed (its
// name, description or who may post), so their apps load them again.
func (h *WSHub) GroupUpdated(groupID string) { h.announceGroup(groupID, false, nil) }

// GroupMembersChanged is GroupUpdated for a change in who is in the group. The
// frame says so (members_changed), because apps then load the members and
// rotate or share their group keys. removed are people who are no longer in
// it, who are told too.
func (h *WSHub) GroupMembersChanged(groupID string, removed ...string) {
	h.announceGroup(groupID, true, removed)
}

func (h *WSHub) announceGroup(groupID string, membersChanged bool, removed []string) {
	for _, id := range removed {
		groupCalls.expel(groupID, id)
	}
	members, err := repository.NewGroupRepository().GetGroupMembers(context.Background(), groupID)
	if err != nil {
		log.Printf("Group update not announced, couldn't load members: %v", err)
		return
	}
	frame := map[string]interface{}{"type": "group_updated", "group_id": groupID}
	if membersChanged {
		frame["members_changed"] = true
	}
	bytes, _ := json.Marshal(frame)
	for _, id := range removed {
		if !slices.ContainsFunc(members, func(m string) bool { return strings.EqualFold(m, id) }) {
			members = append(members, id)
		}
	}
	h.sendToUsers(members, "", bytes)
}

// DisconnectDevice closes the live WebSocket of one of the user's devices, if
// it has one. It is how removing a device cuts it off at once.
func (h *WSHub) DisconnectDevice(userID string, device int) {
	if c := h.clientFor(userID, device); c != nil {
		c.Close()
	}
}

// PublishDevicesChanged tells the user's connected devices that the list of
// devices on the account changed, so each loads it again.
func (h *WSHub) PublishDevicesChanged(userID string) {
	bytes, _ := json.Marshal(map[string]string{"type": "devices_changed"})
	h.sendToUser(userID, bytes)
}

// DisconnectSession closes the user's live WebSocket if it belongs to
// sessionID, which is how signing a device out cuts it off at once. A
// connection from another of their devices is left alone.
func (h *WSHub) DisconnectSession(userID, sessionID string) {
	if sessionID == "" {
		return
	}
	for _, c := range h.connectionsOf(userID) {
		if c.SessionID == sessionID {
			c.Close()
		}
	}
}

// Disappearing messages live from a minute to four weeks. A sender that asks
// for something outside that gets the nearest end, never a message that stays.
const (
	minMessageLife = 60
	maxMessageLife = 28 * 24 * 3600
)

// expiryFor is when a message sent at sent, with a life of seconds, goes away,
// or nil if it doesn't (seconds is zero or less).
func expiryFor(seconds int, sent time.Time) *time.Time {
	if seconds <= 0 {
		return nil
	}
	if seconds < minMessageLife {
		seconds = minMessageLife
	}
	if seconds > maxMessageLife {
		seconds = maxMessageLife
	}
	t := sent.Add(time.Duration(seconds) * time.Second)
	return &t
}

// storeChat saves a chat event as a message.
func storeChat(ctx context.Context, msg models.WSMessage, senderDevice int) error {
	return repository.StoreChat(ctx, msg, senderDevice)
}

// saveChat saves a chat event, with its copies if it came with one per device.
// A variable so tests can run the hub without a database.
var saveChat = func(ctx context.Context, msg models.WSMessage, plan *copyPlan, senderDevice int) error {
	if plan == nil {
		return storeChat(ctx, msg, senderDevice)
	}
	msg.Content = plan.Content
	return repository.StoreChatCopies(ctx, msg, senderDevice, plan.ContentDevice, plan.Others())
}

// sentFrame tells the sender that a message was taken: stored, or dropped
// without telling them because they are blocked. Until it comes, the app keeps
// the message and sends it again after reconnecting, so a message sent into a
// connection that has silently died is not lost.
func sentFrame(msg models.WSMessage) []byte {
	b, _ := json.Marshal(map[string]interface{}{
		"type":       "message_sent",
		"message_id": msg.MessageID,
	})
	return b
}

// serverFeatures are the things this server does that older ones don't. They
// are sent in the hello frame when a connection opens, so the app knows what to
// wait for.
var serverFeatures = []string{"message_sent"}

// helloFrame is the first frame on every connection.
func helloFrame() []byte {
	b, _ := json.Marshal(map[string]interface{}{
		"type":     "hello",
		"features": serverFeatures,
	})
	return b
}

// sendFailedFrame is what the sender is told when a message wasn't accepted.
func sendFailedFrame(msg models.WSMessage) []byte {
	m := map[string]interface{}{
		"type":       "error",
		"error_code": "send_failed",
		"error":      "That message couldn't be sent",
		"message_id": msg.MessageID,
	}
	if msg.GroupID != "" {
		m["group_id"] = msg.GroupID
	} else {
		m["receiver_id"] = msg.ReceiverID
	}
	b, _ := json.Marshal(m)
	return b
}

func (c *WSClient) ReadPump() {
	defer func() {
		Hub.Unregister <- c
		c.Close()
	}()

	c.trySend(helloFrame())

	c.Conn.SetReadLimit(maxSignalSize)
	_ = c.Conn.SetReadDeadline(time.Now().Add(60 * time.Second))
	c.Conn.SetPongHandler(func(string) error {
		_ = c.Conn.SetReadDeadline(time.Now().Add(60 * time.Second))
		return nil
	})

	msgRepo := repository.NewMessageRepository()

	for {
		_, bytes, err := c.Conn.ReadMessage()
		if err != nil {
			break
		}

		var incoming models.WSMessage
		if err := json.Unmarshal(bytes, &incoming); err != nil {
			continue
		}
		// Only call setup may use the larger limit.
		// A chat message with a copy for each device is bigger by design.
		if len(bytes) > maxMessageSize && !isCallSignal(incoming.Type) && !(incoming.Type == "chat" && incoming.GroupID == "" && len(incoming.Copies) > 0) {
			continue
		}
		if handleCallMessage(c, incoming) {
			continue
		}

		switch incoming.Type {
		case "request_status":
			// Strangers are told "offline", whatever the truth, so asking
			// can't be used to find out when someone is around.
			online := Hub.statusVisible(c, incoming.ReceiverID) && Hub.IsOnline(incoming.ReceiverID)

			resp := map[string]interface{}{
				"type":    "user_status",
				"user_id": incoming.ReceiverID,
				"online":  online,
			}
			respBytes, _ := json.Marshal(resp)
			c.trySend(respBytes)

		case "delivered":
			// The recipient's phone reports messages it has received, so the
			// senders can show a second tick.
			go ackDelivered(context.Background(), c.UserID, incoming.MessageIDs)

		case "typing":
			incoming.SenderID = c.UserID
			outboundBytes, _ := json.Marshal(incoming)

			if incoming.GroupID != "" {
				// Only a member can show as typing in a group.
				members, ok := isMember(context.Background(), incoming.GroupID, c.UserID)
				if !ok {
					continue
				}
				Hub.sendToUsers(members, c.UserID, outboundBytes)
			} else if !blockedBy(context.Background(), incoming.ReceiverID, c.UserID) &&
				!pendingRequestFrom(context.Background(), c.UserID, incoming.ReceiverID) &&
				typingFor(context.Background(), c.UserID, incoming.ReceiverID) {
				// Not while the typist has a request of theirs to answer: it
				// would show the sender they are around.
				Hub.sendToUser(incoming.ReceiverID, outboundBytes)
			}

		case "read_receipt":
			incoming.SenderID = c.UserID
			incoming.Timestamp = time.Now()
			outboundBytes, _ := json.Marshal(incoming)

			// Whether to tell the others that this was read. The messages are
			// still marked read for this person either way. If their setting
			// can't be loaded, nothing is sent.
			settings, serr := Hub.settingsOf(context.Background(), c.UserID)
			shareRead := serr == nil && settings.ReadReceipts

			if incoming.GroupID != "" {
				members, ok := isMember(context.Background(), incoming.GroupID, c.UserID)
				if !ok {
					continue
				}
				go func(groupID, userID string) {
					err := msgRepo.UpdateGroupLastRead(context.Background(), groupID, userID)
					if err != nil {
						log.Printf("Async group timestamp update failed over WebSocket: %v", err)
					}
				}(incoming.GroupID, c.UserID)

				if shareRead {
					Hub.sendToUsers(members, c.UserID, outboundBytes)
				}
			} else if !blockedBy(context.Background(), incoming.ReceiverID, c.UserID) &&
				!pendingRequestFrom(context.Background(), c.UserID, incoming.ReceiverID) {
				// A request that isn't accepted yet isn't marked read, and the
				// sender isn't told.
				go func(receiverID, senderID string) {
					err := msgRepo.MarkAsRead(context.Background(), receiverID, senderID)
					if err != nil {
						log.Printf("Failed to update read state flags over WS link: %v", err)
					}
				}(c.UserID, incoming.ReceiverID)

				if serr == nil && readReceiptsFor(context.Background(), c.UserID, incoming.ReceiverID, settings.ReadReceipts) {
					Hub.sendToUser(incoming.ReceiverID, outboundBytes)
				}
			}

		case "chat":
			incoming.SenderID = c.UserID
			incoming.SenderDevice = c.Device
			incoming.Timestamp = time.Now()

			// A message goes to a person or to a group, never both or neither.
			if (incoming.ReceiverID == "") == (incoming.GroupID == "") {
				c.trySend(sendFailedFrame(incoming))
				continue
			}

			// A blocked sender's direct message is dropped: not stored, not
			// delivered, no push. They aren't told: it is confirmed like any other.
			if incoming.GroupID == "" && blockedBy(context.Background(), incoming.ReceiverID, c.UserID) {
				c.trySend(sentFrame(incoming))
				continue
			}

			// A direct message to or from an account with several devices comes
			// with one copy for each. Checked before anything is recorded: a
			// refused message leaves no trace, and the sender can send it again.
			var plan *copyPlan
			if incoming.GroupID == "" {
				var refusal *sendRefusal
				if plan, refusal = planDirectCopies(context.Background(), listDevicesFromDB, c.UserID, c.Device, incoming); refusal != nil {
					c.trySend(refusal.frame)
					continue
				}
			}
			// Each device is sent its own copy, never the list.
			incoming.Copies = nil

			// A disappearing message: the sender says how long it lives, and the
			// server works out when, so everyone agrees on the time.
			incoming.ExpiresAt = expiryFor(incoming.ExpiresIn, incoming.Timestamp)
			incoming.ExpiresIn = 0

			// A first message from someone new is a message request for the
			// receiver, and answering one accepts it. Only the server says so.
			incoming.Request = false
			if incoming.GroupID == "" && incoming.ReceiverID != incoming.SenderID {
				incoming.Request = noteDirectMessage(context.Background(), incoming.SenderID, incoming.ReceiverID)
			}

			// Only members post to a group, and in an admins-only group only
			// admins do (members can still react and vote). Anything else is
			// refused.
			if incoming.GroupID != "" && !mayPostToGroup(context.Background(), incoming) {
				c.trySend(sendFailedFrame(incoming))
				continue
			}

			// With group encryption required, a plaintext group message is
			// refused and the sender is told to update.
			if incoming.GroupID != "" && groupMessageRefused(incoming.Content) {
				c.trySend(updateRequiredFrame(incoming))
				continue
			}

			// Saved before anyone is sent it, so nothing is delivered that isn't
			// kept. Saving here also keeps one sender's messages in order.
			if err := saveChat(context.Background(), incoming, plan, c.Device); err != nil {
				log.Printf("Group/direct write failure: %v", err)
				c.trySend(sendFailedFrame(incoming))
				continue
			}
			c.trySend(sentFrame(incoming))

			// encode is the frame a recipient gets, for the content it is to read.
			var quoted *models.QuotedMessage
			if incoming.ReplyToMessageID != "" {
				// An encrypted original can't be previewed: the server can't read
				// it, and the app shows the quote from its own copy.
				q, err := msgRepo.GetQuote(context.Background(), incoming.ReplyToMessageID, c.UserID, incoming.ReceiverID, incoming.GroupID)
				if err == nil && !models.IsSenderKeyEnvelope(q.Content) {
					quoted = q
				}
			}
			encode := func(content string, sync bool) []byte {
				m := incoming
				m.Content, m.Sync = content, sync
				if quoted == nil {
					b, _ := json.Marshal(m)
					return b
				}
				enriched := map[string]interface{}{
					"type":                m.Type,
					"sender_id":           m.SenderID,
					"sender_device":       m.SenderDevice,
					"receiver_id":         m.ReceiverID,
					"group_id":            m.GroupID,
					"content":             m.Content,
					"message_id":          m.MessageID,
					"reply_to_message_id": m.ReplyToMessageID,
					"timestamp":           m.Timestamp,
					"quoted_message":      quoted,
					"silent":              m.Silent,
					"expires_at":          m.ExpiresAt,
					"request":             m.Request,
				}
				if sync {
					enriched["sync"] = true
				}
				b, _ := json.Marshal(enriched)
				return b
			}
			outboundBytes := encode(incoming.Content, false)

			if plan != nil {
				// One frame for each device, with that device's copy only.
				reachedAll := true
				for _, cp := range plan.Receiver {
					if !Hub.sendToDevice(incoming.ReceiverID, cp.Device, encode(cp.Content, false)) {
						reachedAll = false
					}
				}
				for _, cp := range plan.Sync {
					Hub.sendToDevice(c.UserID, cp.Device, encode(cp.Content, true))
				}
				// A device that isn't connected is woken, as a closed app is.
				if !reachedAll && !incoming.Request {
					pingUsers(incoming.Silent, []string{incoming.ReceiverID})
				}
				continue
			}

			if incoming.GroupID != "" {
				groupRepo := repository.NewGroupRepository()
				members, err := groupRepo.GetGroupMembers(context.Background(), incoming.GroupID)
				if err != nil {
					log.Printf("Failed to resolve channel membership routing: %v", err)
					continue
				}
				// Members with no live connection get a push ping instead.
				pingUsers(incoming.Silent, Hub.sendToUsers(members, c.UserID, outboundBytes))
				// The sender's other devices get it too, as a message they sent,
				// so a group reads the same on each of them.
				Hub.sendToOtherDevices(c.UserID, c.Device, encode(incoming.Content, true))
			} else {
				// A request is delivered, but nobody is woken for it.
				if !Hub.sendToUser(incoming.ReceiverID, outboundBytes) && !incoming.Request {
					pingUsers(incoming.Silent, []string{incoming.ReceiverID})
				}
			}
		}
	}
}

func (c *WSClient) WritePump() {
	ticker := time.NewTicker(54 * time.Second)
	defer func() {
		ticker.Stop()
		c.Close()
	}()

	for {
		select {
		case <-c.done:
			return

		case message := <-c.Send:
			_ = c.Conn.SetWriteDeadline(time.Now().Add(10 * time.Second))

			w, err := c.Conn.NextWriter(websocket.TextMessage)
			if err != nil {
				return
			}
			_, _ = w.Write(message)

			if err := w.Close(); err != nil {
				return
			}

		case <-ticker.C:
			_ = c.Conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if err := c.Conn.WriteMessage(websocket.PingMessage, nil); err != nil {
				return
			}
		}
	}
}

// pushPing is how the hub asks for push pings. A variable so tests can see who
// would be pinged without the push service and its database.
var pushPing = func(userIDs []string) { Push.NotifyUsers(userIDs) }

// pingUsers sends push pings to users who weren't reached live, unless the
// message is a silent action: nobody is woken for a reaction.
func pingUsers(silent bool, userIDs []string) {
	if silent || len(userIDs) == 0 {
		return
	}
	pushPing(userIDs)
}
