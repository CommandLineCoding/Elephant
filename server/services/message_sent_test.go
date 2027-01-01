package services

import (
	"testing"
	"time"
)

func TestAConnectionOpensWithTheServersFeatures(t *testing.T) {
	alice := connect(t, "alice")
	hello := alice.read(t, "hello")
	features, _ := hello["features"].([]interface{})
	for _, f := range features {
		if f == "message_sent" {
			return
		}
	}
	t.Fatalf("hello does not offer message_sent: %v", hello)
}

func TestAStoredMessageIsConfirmedToItsSender(t *testing.T) {
	// Delivery looks up the recipient's devices, so this needs the database.
	aliceID, bobID := newTestUser(t), newTestUser(t)
	alice, bob := connect(t, aliceID), connect(t, bobID)
	id := "00000000-0000-0000-0000-0000000000c1"
	alice.send(t, chatFrame(bobID, id, nil))

	if got := alice.read(t, "message_sent"); got["message_id"] != id {
		t.Fatalf("confirmed %v, sent %s", got["message_id"], id)
	}
	if got := bob.read(t, "chat"); got["message_id"] != id {
		t.Fatalf("bob got %v", got["message_id"])
	}
}

func TestABlockedSenderIsConfirmedAsUsual(t *testing.T) {
	setBlocks(t, [2]string{"bob", "alice"})
	alice, bob := connect(t, "alice"), connect(t, "bob")
	id := "00000000-0000-0000-0000-0000000000c2"
	alice.send(t, chatFrame("bob", id, nil))

	// Alice can't tell she is blocked: her message is confirmed like any other.
	if got := alice.read(t, "message_sent"); got["message_id"] != id {
		t.Fatalf("confirmed %v, sent %s", got["message_id"], id)
	}
	// Bob gets nothing.
	deadline := time.After(300 * time.Millisecond)
	for {
		select {
		case m, ok := <-bob.inbox:
			if !ok {
				return
			}
			if m["type"] == "chat" {
				t.Fatalf("a blocked sender's message was delivered: %v", m)
			}
		case <-deadline:
			return
		}
	}
}
