package services

import (
	"context"
	"log"

	"github.com/commandlinecoding/elephant/server/repository"
)

// chatPrivacyLoader returns owner's override for peer, or nil. A variable so
// the hub tests, which run without a database, can stub it.
var chatPrivacyLoader = func(ctx context.Context, ownerID, peerID string) (*repository.ChatPrivacy, error) {
	return repository.NewChatPrivacyRepository().Get(ctx, ownerID, peerID)
}

// chatPrivacyForOwner loads all of owner's overrides, keyed by peer ID. A
// variable for the same reason as chatPrivacyLoader.
var chatPrivacyForOwner = func(ctx context.Context, ownerID string) (map[string]repository.ChatPrivacy, error) {
	return repository.NewChatPrivacyRepository().ForOwner(ctx, ownerID)
}

// onlineFor is the online-status setting that applies when owner tells peer
// whether they are online: owner's override for that peer, or else the global
// setting. An error means it can't be known.
func onlineFor(ctx context.Context, ownerID, peerID, global string) (string, error) {
	o, err := chatPrivacyLoader(ctx, ownerID, peerID)
	if err != nil {
		return "", err
	}
	if o != nil && o.OnlineStatus != nil {
		return *o.OnlineStatus, nil
	}
	return global, nil
}

// readReceiptsFor reports whether reader's read receipts reach sender: reader's
// override for sender, or else the global setting. Fails closed: if the
// override can't be loaded, nothing is shared.
func readReceiptsFor(ctx context.Context, readerID, senderID string, global bool) bool {
	o, err := chatPrivacyLoader(ctx, readerID, senderID)
	if err != nil {
		log.Printf("Read receipt not shared, couldn't load the chat's setting: %v", err)
		return false
	}
	if o != nil && o.ReadReceipts != nil {
		return *o.ReadReceipts
	}
	return global
}

// typingFor reports whether typist's typing indicator reaches receiver. Typing
// is on unless the typist turned it off for that person. Fails closed.
func typingFor(ctx context.Context, typistID, receiverID string) bool {
	o, err := chatPrivacyLoader(ctx, typistID, receiverID)
	if err != nil {
		log.Printf("Typing not shared, couldn't load the chat's setting: %v", err)
		return false
	}
	if o != nil && o.Typing != nil {
		return *o.Typing
	}
	return true
}
