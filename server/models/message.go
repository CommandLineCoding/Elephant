package models

import "time"

type QuotedMessage struct {
	ID       string `json:"id"`
	SenderID string `json:"sender_id"`
	Content  string `json:"content"`
}

type Message struct {
	ID         string `json:"id"`
	SenderID   string `json:"sender_id"`
	ReceiverID string `json:"receiver_id,omitempty"`
	// SenderDevice is the number of the sender's device that sent it, which the
	// reader needs to pick the right session to decrypt with.
	SenderDevice     int            `json:"sender_device,omitempty"`
	GroupID          string         `json:"group_id,omitempty"`
	Content          string         `json:"content"`
	CreatedAt        time.Time      `json:"created_at"`
	IsRead           bool           `json:"is_read"`
	EditedAt         *time.Time     `json:"edited_at,omitempty"`
	DeletedAt        *time.Time     `json:"deleted_at,omitempty"`
	DeliveredAt      *time.Time     `json:"delivered_at,omitempty"`
	ExpiresAt        *time.Time     `json:"expires_at,omitempty"`
	ReplyToMessageID *string        `json:"reply_to_message_id,omitempty"`
	QuotedMessage    *QuotedMessage `json:"quoted_message,omitempty"`
	// Silent marks a message that carries an action, or keys between two apps,
	// rather than something to read. An app that can't open one doesn't show a
	// placeholder for it.
	Silent bool `json:"silent,omitempty"`
}
