package models

import "time"

// MessageCopy is a message encrypted for one device of an account.
type MessageCopy struct {
	UserID  string `json:"user_id"`
	Device  int    `json:"device"`
	Content string `json:"content"`
}

type WSMessage struct {
	Type     string `json:"type"`
	SenderID string `json:"sender_id,omitempty"`
	// SenderDevice is the sender's device that sent it, so a recipient knows
	// which session to decrypt with. Only the server sets it.
	SenderDevice     int       `json:"sender_device,omitempty"`
	ReceiverID       string    `json:"receiver_id,omitempty"`
	GroupID          string    `json:"group_id,omitempty"`
	Content          string    `json:"content,omitempty"`
	MessageID        string    `json:"message_id,omitempty"`
	ReplyToMessageID string    `json:"reply_to_message_id,omitempty"`
	Timestamp        time.Time `json:"timestamp,omitempty"`
	CallID           string    `json:"call_id,omitempty"`
	Reason           string    `json:"reason,omitempty"`
	Silent           bool      `json:"silent,omitempty"` // an action carried in a chat message (migration 017)

	// ExpiresIn is how many seconds a disappearing message lives, as the sender
	// says. The server turns it into ExpiresAt, which is what recipients see.
	// Request is set on a direct message that is a message request for its
	// receiver. Only the server sets it.
	Request bool `json:"request,omitempty"`

	// Copies is a direct message encrypted once for each device that should
	// read it: each of the receiver's devices and each of the sender's other
	// devices (the sync copies). The server stores each copy and delivers it to
	// its device only, so a frame to a device never carries the others.
	Copies []MessageCopy `json:"copies,omitempty"`
	// Sync is set on the copy for the sender's own other device: it is a message
	// this account sent, from another device. Only the server sets it.
	Sync bool `json:"sync,omitempty"`

	ExpiresIn  int        `json:"expires_in,omitempty"`
	ExpiresAt  *time.Time `json:"expires_at,omitempty"`
	MessageIDs []string   `json:"message_ids,omitempty"`
}
