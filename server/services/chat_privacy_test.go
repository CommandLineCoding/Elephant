package services

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/repository"
)

// setChatPrivacy makes the per-person settings say what the test needs. Keys
// are "owner>peer". The tests that use it restore the stubs when they end.
func setChatPrivacy(t *testing.T, byPair map[string]repository.ChatPrivacy, fail bool) {
	t.Helper()
	oldOne, oldAll := chatPrivacyLoader, chatPrivacyForOwner
	t.Cleanup(func() { chatPrivacyLoader, chatPrivacyForOwner = oldOne, oldAll })
	chatPrivacyLoader = func(_ context.Context, owner, peer string) (*repository.ChatPrivacy, error) {
		if fail {
			return nil, errors.New("db down")
		}
		if c, ok := byPair[owner+">"+peer]; ok {
			return &c, nil
		}
		return nil, nil
	}
	chatPrivacyForOwner = func(_ context.Context, owner string) (map[string]repository.ChatPrivacy, error) {
		if fail {
			return nil, errors.New("db down")
		}
		out := map[string]repository.ChatPrivacy{}
		for k, c := range byPair {
			if len(k) > len(owner) && k[:len(owner)+1] == owner+">" {
				out[k[len(owner)+1:]] = c
			}
		}
		return out, nil
	}
}

func str(s string) *string { return &s }
func boolp(b bool) *bool   { return &b }

func TestTypingOffForOnePersonOnly(t *testing.T) {
	setChatPrivacy(t, map[string]repository.ChatPrivacy{"ty-me>ty-shy": {Typing: boolp(false)}}, false)
	if typingFor(context.Background(), "ty-me", "ty-shy") {
		t.Error("typing reached the person it was turned off for")
	}
	if !typingFor(context.Background(), "ty-me", "ty-friend") {
		t.Error("typing was turned off for everyone, not just one person")
	}
}

func TestTypingFailsClosedWhenTheSettingCantBeLoaded(t *testing.T) {
	setChatPrivacy(t, nil, true)
	if typingFor(context.Background(), "ty-me", "ty-friend") {
		t.Error("typing was sent though the setting couldn't be read")
	}
}

func TestReadReceiptOverridesTheGlobalSettingForOnePerson(t *testing.T) {
	setChatPrivacy(t, map[string]repository.ChatPrivacy{
		"rr-me>rr-quiet":  {ReadReceipts: boolp(false)},
		"rr-me>rr-friend": {ReadReceipts: boolp(true)},
	}, false)
	ctx := context.Background()
	// Global on: one person is cut off, another gets it, and nobody else changes.
	if readReceiptsFor(ctx, "rr-me", "rr-quiet", true) {
		t.Error("a read receipt reached the person it was turned off for")
	}
	if !readReceiptsFor(ctx, "rr-me", "rr-friend", true) {
		t.Error("a read receipt was held back from someone it was turned on for")
	}
	if !readReceiptsFor(ctx, "rr-me", "rr-other", true) {
		t.Error("the global setting was ignored for someone with no override")
	}
	// Global off: an override can still allow one person.
	if !readReceiptsFor(ctx, "rr-me", "rr-friend", false) {
		t.Error("an override to allow receipts didn't win over the global off")
	}
}

func TestReadReceiptFailsClosedWhenTheOverrideCantBeLoaded(t *testing.T) {
	setChatPrivacy(t, nil, true)
	if readReceiptsFor(context.Background(), "rr-me", "rr-friend", true) {
		t.Error("a read receipt was sent though the setting couldn't be read")
	}
}

func TestOnlineStatusForOneContactFollowsTheirOverride(t *testing.T) {
	setChatPrivacy(t, map[string]repository.ChatPrivacy{
		"on-me>on-hidden": {OnlineStatus: str(repository.AudienceNobody)},
	}, false)
	ctx := context.Background()
	got, err := onlineFor(ctx, "on-me", "on-hidden", repository.AudienceEveryone)
	if err != nil || got != repository.AudienceNobody {
		t.Errorf("for the hidden contact: %q, %v; want nobody", got, err)
	}
	got, err = onlineFor(ctx, "on-me", "on-other", repository.AudienceEveryone)
	if err != nil || got != repository.AudienceEveryone {
		t.Errorf("for another contact: %q, %v; want the global setting", got, err)
	}
}

func TestPresenceIsNotSentToAContactWhoIsHiddenFrom(t *testing.T) {
	setChatPrivacy(t, map[string]repository.ChatPrivacy{
		"pr-me>pr-hidden": {OnlineStatus: str(repository.AudienceNobody)},
	}, false)
	setContacts(t, map[string][]string{"pr-me": {"pr-hidden", "pr-friend"}})
	me := connect(t, "pr-me")
	hidden := hubClient(t, "pr-hidden")
	friend := hubClient(t, "pr-friend")
	_ = me

	Hub.broadcastStatus("pr-me", true)
	if _, ok := received(friend, "user_status", 2*time.Second); !ok {
		t.Error("the friend who can see the status wasn't told")
	}
	if m, ok := received(hidden, "user_status", 300*time.Millisecond); ok {
		t.Errorf("the hidden contact was told: %v", m)
	}
}

func TestPresenceIsNotSentAtAllWhenTheOverridesCantBeLoaded(t *testing.T) {
	setChatPrivacy(t, nil, true)
	setContacts(t, map[string][]string{"pf-me": {"pf-friend"}})
	connect(t, "pf-me")
	friend := hubClient(t, "pf-friend")
	Hub.broadcastStatus("pf-me", true)
	if m, ok := received(friend, "user_status", 300*time.Millisecond); ok {
		t.Errorf("a status went out though the settings couldn't be read: %v", m)
	}
}
