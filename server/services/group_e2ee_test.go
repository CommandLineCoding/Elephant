package services

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/env"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
)

// encrypted is a group message's content as the app sends it once group
// messages are encrypted: a sender-key envelope.
func encrypted(ciphertext string) string {
	b, _ := json.Marshal(map[string]interface{}{"type": 4, "ciphertext": ciphertext})
	return string(b)
}

// requireGroupE2EE turns GROUP_E2EE_REQUIRED on or off for a test.
func requireGroupE2EE(t *testing.T, on bool) {
	t.Helper()
	old := env.GROUP_E2EE_REQUIRED
	env.GROUP_E2EE_REQUIRED = "false"
	if on {
		env.GROUP_E2EE_REQUIRED = "true"
	}
	t.Cleanup(func() { env.GROUP_E2EE_REQUIRED = old })
}

func TestPlaintextGroupMessagesAreRefusedOnlyWhenRequired(t *testing.T) {
	requireGroupE2EE(t, false)
	if groupMessageRefused(envelope("hello")) {
		t.Error("plaintext was refused though encryption isn't required")
	}
	requireGroupE2EE(t, true)
	for name, content := range map[string]string{
		"plaintext":       envelope("hello"),
		"a direct frame":  `{"type":3,"ciphertext":"x"}`,
		"not an envelope": "hello",
		"nothing":         "",
	} {
		if !groupMessageRefused(content) {
			t.Errorf("%s was accepted though encryption is required", name)
		}
	}
	if groupMessageRefused(encrypted("x")) {
		t.Error("an encrypted message was refused")
	}
}

func TestAMembersSilentEncryptedFrameIsLetIntoAnAdminsOnlyGroup(t *testing.T) {
	member := func(content string, silent bool) models.WSMessage {
		return models.WSMessage{GroupID: "g", SenderID: "u", Content: content, Silent: silent}
	}
	cases := []struct {
		name string
		msg  models.WSMessage
		want bool
	}{
		{"a silent encrypted frame (a reaction the server can't read)", member(encrypted("x"), true), true},
		{"an encrypted message that is not silent", member(encrypted("x"), false), false},
		{"a silent frame that is plaintext and not an action", member(envelope("hello"), true), false},
	}
	for _, c := range cases {
		stubGroupPosting(t, false, true, nil)
		if got := mayPostToGroup(context.Background(), c.msg); got != c.want {
			t.Errorf("%s: %v, want %v", c.name, got, c.want)
		}
	}
	// And only a member's: someone outside the group still can't.
	stubGroupPosting(t, false, false, nil)
	if mayPostToGroup(context.Background(), member(encrypted("x"), true)) {
		t.Error("a silent encrypted frame from someone outside the group was accepted")
	}
}

// groupWithMembers makes a real group with an admin and a member, connected.
func groupWithMembers(t *testing.T) (groupID string, admin, member *testClient) {
	t.Helper()
	db := pushTestDB(t)
	old := groupPosting
	groupPosting = func(ctx context.Context, g, u string) (bool, bool, error) {
		return repository.NewGroupRepository().MayPost(ctx, g, u)
	}
	t.Cleanup(func() { groupPosting = old })

	adminID, memberID := newTestUser(t), newTestUser(t)
	group, err := repository.NewGroupRepository().Create(context.Background(), "Secure", adminID)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = db.Exec(context.Background(), "DELETE FROM groups WHERE id = $1::uuid", group.ID) })
	if err := repository.NewGroupRepository().AddMember(context.Background(), group.ID, memberID); err != nil {
		t.Fatal(err)
	}
	return group.ID, connect(t, adminID), connect(t, memberID)
}

// delivered reports whether c is sent the chat message id within a moment.
func delivered(c *testClient, id string) bool {
	timeout := time.After(700 * time.Millisecond)
	for {
		select {
		case m, ok := <-c.inbox:
			if !ok {
				return false
			}
			if m["type"] == "chat" && m["message_id"] == id {
				return true
			}
		case <-timeout:
			return false
		}
	}
}

func TestPlaintextToAGroupOverTheWire(t *testing.T) {
	groupID, admin, member := groupWithMembers(t)
	send := func(from *testClient, id, content string) {
		from.send(t, map[string]interface{}{"type": "chat", "group_id": groupID, "message_id": id, "content": content})
	}
	const plain = "00000000-0000-0000-0000-0000000000b1"
	const enc = "00000000-0000-0000-0000-0000000000b2"
	const plain2 = "00000000-0000-0000-0000-0000000000b3"

	requireGroupE2EE(t, false)
	send(member, plain, envelope("hello"))
	if !delivered(admin, plain) {
		t.Fatal("plaintext was not delivered though encryption isn't required")
	}

	requireGroupE2EE(t, true)
	send(member, plain2, envelope("hello again"))
	if delivered(admin, plain2) {
		t.Error("plaintext was delivered though encryption is required")
	}
	frame := member.read(t, "error")
	if frame["error_code"] != "update_required" || frame["group_id"] != groupID || frame["message_id"] != plain2 {
		t.Errorf("the sender was told %v", frame)
	}

	send(member, enc, encrypted("sealed"))
	if !delivered(admin, enc) {
		t.Error("an encrypted message was not delivered when encryption is required")
	}
}

func TestMembershipChangesAreAnnouncedAsSuch(t *testing.T) {
	groupID, admin, member := groupWithMembers(t)

	Hub.GroupMembersChanged(groupID)
	for name, c := range map[string]*testClient{"the admin": admin, "the member": member} {
		m := c.read(t, "group_updated")
		if m["group_id"] != groupID || m["members_changed"] != true {
			t.Errorf("%s was told %v", name, m)
		}
	}

	// A plain change (a rename) doesn't say members changed.
	Hub.GroupUpdated(groupID)
	if m := admin.read(t, "group_updated"); m["members_changed"] != nil {
		t.Errorf("a rename was announced as a membership change: %v", m)
	}
}

func TestAReplyToAnEncryptedMessageIsNotPreviewedByTheServer(t *testing.T) {
	groupID, admin, member := groupWithMembers(t)
	msgRepo := repository.NewMessageRepository()
	const origEnc = "00000000-0000-0000-0000-0000000000c1"
	const origPlain = "00000000-0000-0000-0000-0000000000c2"
	const replyEnc = "00000000-0000-0000-0000-0000000000c3"
	const replyPlain = "00000000-0000-0000-0000-0000000000c4"

	send := func(id, content, replyTo string) {
		m := map[string]interface{}{"type": "chat", "group_id": groupID, "message_id": id, "content": content}
		if replyTo != "" {
			m["reply_to_message_id"] = replyTo
		}
		member.send(t, m)
	}
	waitStored := func(id string) {
		for i := 0; i < 50; i++ {
			if _, err := msgRepo.GetMessagePreview(context.Background(), id); err == nil {
				return
			}
			time.Sleep(40 * time.Millisecond)
		}
		t.Fatalf("message %s was never stored", id)
	}
	reply := func(id string) map[string]interface{} {
		timeout := time.After(2 * time.Second)
		for {
			select {
			case m := <-admin.inbox:
				if m["type"] == "chat" && m["message_id"] == id {
					return m
				}
			case <-timeout:
				t.Fatalf("reply %s was not delivered", id)
			}
		}
	}

	send(origEnc, encrypted("secret"), "")
	send(origPlain, envelope("open"), "")
	waitStored(origEnc)
	waitStored(origPlain)

	send(replyEnc, encrypted("re secret"), origEnc)
	if m := reply(replyEnc); m["quoted_message"] != nil || m["reply_to_message_id"] != origEnc {
		t.Errorf("an encrypted original was quoted by the server: %v", m)
	}
	send(replyPlain, envelope("re open"), origPlain)
	if m := reply(replyPlain); m["quoted_message"] == nil {
		t.Errorf("a plaintext original lost its quote: %v", m)
	}
}
