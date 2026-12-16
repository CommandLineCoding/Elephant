package repository

import (
	"context"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
)

func TestChatPrivacyIsSetReadAndRemoved(t *testing.T) {
	ctx := context.Background()
	repo := NewChatPrivacyRepository()
	me, peer := contactTestUser(t, "cp-me"), contactTestUser(t, "cp-peer")

	if got, err := repo.Get(ctx, me, peer); err != nil || got != nil {
		t.Fatalf("nothing set yet: %v, %v", got, err)
	}
	off := "nobody"
	if err := repo.Set(ctx, me, peer, ChatPrivacy{OnlineStatus: &off, ReadReceipts: boolPtr(false)}); err != nil {
		t.Fatal(err)
	}
	got, err := repo.Get(ctx, me, peer)
	if err != nil || got == nil || *got.OnlineStatus != "nobody" || *got.ReadReceipts != false || got.Typing != nil {
		t.Fatalf("after set: %+v, %v", got, err)
	}

	// Setting again replaces it: typing now set, online status back to global.
	if err := repo.Set(ctx, me, peer, ChatPrivacy{Typing: boolPtr(false)}); err != nil {
		t.Fatal(err)
	}
	got, _ = repo.Get(ctx, me, peer)
	if got.OnlineStatus != nil || got.ReadReceipts != nil || got.Typing == nil || *got.Typing {
		t.Errorf("replace kept old fields: %+v", got)
	}

	list, err := repo.ListForOwner(ctx, me)
	if err != nil || len(list) != 1 || list[0].UserID != peer {
		t.Errorf("list: %+v, %v", list, err)
	}

	// Setting nothing removes the override.
	if err := repo.Set(ctx, me, peer, ChatPrivacy{}); err != nil {
		t.Fatal(err)
	}
	if got, _ := repo.Get(ctx, me, peer); got != nil {
		t.Errorf("an empty override was kept: %+v", got)
	}
}

func TestChatPrivacyIsGoneWithItsOwnerOrPeer(t *testing.T) {
	ctx := context.Background()
	repo := NewChatPrivacyRepository()
	me, peer := contactTestUser(t, "cpc-me"), contactTestUser(t, "cpc-peer")
	if err := repo.Set(ctx, me, peer, ChatPrivacy{Typing: boolPtr(false)}); err != nil {
		t.Fatal(err)
	}
	if _, err := config.DB.Exec(ctx, "DELETE FROM users WHERE id = $1::uuid", peer); err != nil {
		t.Fatal(err)
	}
	list, _ := repo.ListForOwner(ctx, me)
	if len(list) != 0 {
		t.Errorf("an override outlived the person it was for: %+v", list)
	}
}

// The history and the chat list show a read tick only if the reader's
// receipts reach the sender, per person.
func TestAPersonsReadReceiptsAreHiddenFromOnlyThatPerson(t *testing.T) {
	ctx := context.Background()
	messages, repo := NewMessageRepository(), NewChatPrivacyRepository()
	sender, quiet, friend := contactTestUser(t, "rm-sender"), contactTestUser(t, "rm-quiet"), contactTestUser(t, "rm-friend")

	for _, to := range []string{quiet, friend} {
		if _, err := messages.CreateMessage(ctx, sender, to, "hi", "", 1); err != nil {
			t.Fatal(err)
		}
		if err := messages.MarkAsRead(ctx, to, sender); err != nil {
			t.Fatal(err)
		}
	}
	// quiet turns read receipts off for the sender only.
	if err := repo.Set(ctx, quiet, sender, ChatPrivacy{ReadReceipts: boolPtr(false)}); err != nil {
		t.Fatal(err)
	}

	readOf := func(to string) bool {
		t.Helper()
		hist, err := messages.GetChatHistory(ctx, sender, 1, to, time.Now().Add(time.Minute), 50)
		if err != nil || len(hist) == 0 {
			t.Fatalf("history: %v %d", err, len(hist))
		}
		return hist[len(hist)-1].IsRead
	}
	if readOf(quiet) {
		t.Error("the sender can see that the quiet person read their message")
	}
	if !readOf(friend) {
		t.Error("the sender can't see the friend's read tick: the override leaked to others")
	}

	// The chat list shows the same tick for the last message.
	convs, err := messages.GetConversations(ctx, sender, 1)
	if err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for _, c := range convs {
		seen[c.ID] = c.IsRead
	}
	if seen[quiet] {
		t.Error("the chat list shows the quiet person's read tick")
	}
	if !seen[friend] {
		t.Error("the chat list lost the friend's read tick")
	}
}

func boolPtr(b bool) *bool { return &b }
