package repository

import (
	"context"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
)

// fanOutMessage stores a message as the server does for one with copies: the
// content is the receiver's copy for contentDevice, sent from senderDevice,
// and each entry of copies is "user/device" -> that device's copy.
func fanOutMessage(t *testing.T, from, to string, senderDevice, contentDevice int, content string, at time.Time, copies map[[2]interface{}]string) string {
	t.Helper()
	var id string
	err := config.DB.QueryRow(context.Background(), `
		INSERT INTO messages (sender_id, receiver_id, content, content_device, sender_device, created_at)
		VALUES ($1::uuid, $2::uuid, $3, $4, $5, $6) RETURNING id::text`,
		from, to, content, contentDevice, senderDevice, at).Scan(&id)
	if err != nil {
		t.Fatal(err)
	}
	for k, c := range copies {
		if _, err := config.DB.Exec(context.Background(), `
			INSERT INTO message_copies (message_id, target_user, target_device, content) VALUES ($1::uuid, $2::uuid, $3, $4)`,
			id, k[0], k[1], c); err != nil {
			t.Fatal(err)
		}
	}
	return id
}

func historyFor(t *testing.T, reader string, device int, peer string) map[string]string {
	t.Helper()
	msgs, err := NewMessageRepository().GetChatHistory(context.Background(), reader, device, peer, time.Now().Add(time.Hour), 50)
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]string{}
	for _, m := range msgs {
		out[m.ID] = m.Content
	}
	return out
}

func TestEachDeviceReadsItsOwnCopyInTheHistory(t *testing.T) {
	alice, bob := contactTestUser(t, "dh1a"), contactTestUser(t, "dh1b")
	now := time.Now().Add(-time.Minute)
	id := fanOutMessage(t, alice, bob, 1, 1, "bob-1", now, map[[2]interface{}]string{
		{bob, 2}: "bob-2", {alice, 2}: "alice-2",
	})

	for _, tc := range []struct {
		name   string
		reader string
		device int
		peer   string
		want   string
		seen   bool
	}{
		{"bob's first device reads the content", bob, 1, alice, "bob-1", true},
		{"bob's second device reads its copy", bob, 2, alice, "bob-2", true},
		{"alice's other device reads its sync copy", alice, 2, bob, "alice-2", true},
		{"the sending device reads the content as before", alice, 1, bob, "bob-1", true},
		{"a device with no copy sees nothing", bob, 3, alice, "", false},
		{"a device of alice with no copy sees nothing", alice, 3, bob, "", false},
	} {
		got, ok := historyFor(t, tc.reader, tc.device, tc.peer)[id]
		if ok != tc.seen || got != tc.want {
			t.Errorf("%s: saw=%v content=%q, want saw=%v content=%q", tc.name, ok, got, tc.seen, tc.want)
		}
	}
}

func TestADeviceLinkedLaterDoesNotSeeOlderMessages(t *testing.T) {
	alice, bob := contactTestUser(t, "dh2a"), contactTestUser(t, "dh2b")
	old := sendMsg(t, alice, bob, "before the link", time.Now().Add(-time.Hour)) // for bob's device 1, from alice's 1
	bobReply := sendMsg(t, bob, alice, "my reply", time.Now().Add(-50*time.Minute))
	after := fanOutMessage(t, alice, bob, 1, 1, "bob-1", time.Now().Add(-time.Minute), map[[2]interface{}]string{{bob, 2}: "bob-2"})

	seenByNew := historyFor(t, bob, 2, alice)
	if _, ok := seenByNew[old]; ok {
		t.Error("a device linked later saw an older message to the account")
	}
	if _, ok := seenByNew[bobReply]; ok {
		t.Error("a device linked later saw an older message the account sent from another device")
	}
	if seenByNew[after] != "bob-2" {
		t.Errorf("it didn't see the message made for it: %v", seenByNew)
	}
	// The first device still sees everything it did.
	first := historyFor(t, bob, 1, alice)
	if first[old] != "before the link" || first[bobReply] != "my reply" || first[after] != "bob-1" {
		t.Errorf("the first device sees %v", first)
	}
}

func TestTheContentIsOnlyForTheDeviceItWasMadeFor(t *testing.T) {
	alice, bob := contactTestUser(t, "dh3a"), contactTestUser(t, "dh3b")
	// Bob's device 1 was removed; the content is for his device 2.
	id := fanOutMessage(t, alice, bob, 1, 2, "bob-2", time.Now().Add(-time.Minute), map[[2]interface{}]string{{bob, 3}: "bob-3"})

	if got := historyFor(t, bob, 2, alice)[id]; got != "bob-2" {
		t.Errorf("device 2 read %q", got)
	}
	if got := historyFor(t, bob, 3, alice)[id]; got != "bob-3" {
		t.Errorf("device 3 read %q", got)
	}
	if _, ok := historyFor(t, bob, 1, alice)[id]; ok {
		t.Error("device 1 was shown a ciphertext made for device 2")
	}
}

func TestTheConversationListShowsEachDeviceItsOwnLastMessageAndUnreadCount(t *testing.T) {
	ctx := context.Background()
	alice, bob := contactTestUser(t, "dh4a"), contactTestUser(t, "dh4b")
	sendMsg(t, alice, bob, "old one", time.Now().Add(-time.Hour))
	fanOutMessage(t, alice, bob, 1, 1, "bob-1", time.Now().Add(-time.Minute), map[[2]interface{}]string{{bob, 2}: "bob-2"})
	repo := NewMessageRepository()

	last := func(user string, device int) (msg string, unread int, found bool) {
		list, err := repo.GetConversations(ctx, user, device)
		if err != nil {
			t.Fatal(err)
		}
		for _, c := range list {
			return c.LastMessage, c.UnreadCount, true
		}
		return "", 0, false
	}
	if msg, unread, found := last(bob, 1); !found || msg != "bob-1" || unread != 2 {
		t.Errorf("bob's first device: %q, %d unread (found %v), want bob-1 and 2", msg, unread, found)
	}
	// The second device never saw the old message: its last message is its own
	// copy, and it counts only what it can read.
	if msg, unread, found := last(bob, 2); !found || msg != "bob-2" || unread != 1 {
		t.Errorf("bob's second device: %q, %d unread (found %v), want bob-2 and 1", msg, unread, found)
	}
	// A device that has nothing to read has no conversation.
	if _, _, found := last(bob, 3); found {
		t.Error("a device with no readable message got a conversation")
	}
}

func TestADeviceThatSentAMessageSeesItInItsOwnConversationList(t *testing.T) {
	ctx := context.Background()
	alice, bob := contactTestUser(t, "dh5a"), contactTestUser(t, "dh5b")
	fanOutMessage(t, alice, bob, 2, 1, "bob-1", time.Now().Add(-time.Minute), map[[2]interface{}]string{{alice, 1}: "alice-1"})

	list, err := NewMessageRepository().GetConversations(ctx, alice, 2)
	if err != nil || len(list) != 1 || list[0].LastMessage != "bob-1" {
		t.Errorf("the sending device's list: %+v, %v", list, err)
	}
	list, err = NewMessageRepository().GetConversations(ctx, alice, 1)
	if err != nil || len(list) != 1 || list[0].LastMessage != "alice-1" {
		t.Errorf("the other device's list: %+v, %v", list, err)
	}
}

func TestDeletingForEveryoneDeletesEveryCopy(t *testing.T) {
	ctx := context.Background()
	alice, bob := contactTestUser(t, "dh6a"), contactTestUser(t, "dh6b")
	id := fanOutMessage(t, alice, bob, 1, 1, "bob-1", time.Now().Add(-time.Minute), map[[2]interface{}]string{
		{bob, 2}: "bob-2", {alice, 2}: "alice-2",
	})

	if _, err := NewMessageRepository().DeleteForEveryone(ctx, alice, id); err != nil {
		t.Fatal(err)
	}

	if n := countRows(t, `SELECT count(*) FROM message_copies WHERE message_id = $1::uuid`, id); n != 0 {
		t.Errorf("%d copies of a deleted message were kept", n)
	}
	// Someone else's attempt changes nothing.
	other := fanOutMessage(t, alice, bob, 1, 1, "x", time.Now(), map[[2]interface{}]string{{bob, 2}: "y"})
	if _, err := NewMessageRepository().DeleteForEveryone(ctx, bob, other); err == nil {
		t.Error("someone deleted another person's message")
	}
	if n := countRows(t, `SELECT count(*) FROM message_copies WHERE message_id = $1::uuid`, other); n != 1 {
		t.Errorf("a refused delete removed copies: %d left", n)
	}
}

func TestAMessageSentOverRESTRecordsItsDevice(t *testing.T) {
	alice, bob := contactTestUser(t, "dh7a"), contactTestUser(t, "dh7b")
	m, err := NewMessageRepository().CreateMessage(context.Background(), alice, bob, "hi", "", 3)
	if err != nil {
		t.Fatal(err)
	}
	if n := countRows(t, `SELECT count(*) FROM messages WHERE id = $1::uuid AND sender_device = 3`, m.ID); n != 1 {
		t.Error("the sending device was not recorded")
	}
	if _, ok := historyFor(t, alice, 3, bob)[m.ID]; !ok {
		t.Error("the device that sent it can't see it")
	}
	if _, ok := historyFor(t, alice, 1, bob)[m.ID]; ok {
		t.Error("another device saw a message it has no copy of")
	}
}

func TestTheHistoryTellsSilentMessagesFromOrdinaryOnes(t *testing.T) {
	alice, bob := contactTestUser(t, "dh6a"), contactTestUser(t, "dh6b")
	now := time.Now().Add(-time.Minute)
	plain := fanOutMessage(t, alice, bob, 1, 1, "hello", now, nil)
	quiet := fanOutMessage(t, alice, bob, 1, 1, "keys", now.Add(time.Second), nil)
	if _, err := config.DB.Exec(context.Background(), `UPDATE messages SET silent = TRUE WHERE id = $1::uuid`, quiet); err != nil {
		t.Fatal(err)
	}

	msgs, err := NewMessageRepository().GetChatHistory(context.Background(), bob, 1, alice, time.Now().Add(time.Hour), 50)
	if err != nil {
		t.Fatal(err)
	}
	silent := map[string]bool{}
	for _, m := range msgs {
		silent[m.ID] = m.Silent
	}
	if len(silent) != 2 || silent[plain] || !silent[quiet] {
		t.Fatalf("silent flags = %v, want only %s silent", silent, quiet)
	}
}
