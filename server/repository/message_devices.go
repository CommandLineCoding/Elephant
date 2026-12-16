package repository

import (
	"context"
	"errors"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
)

// DeviceNumbers returns the numbers of the user's devices, lowest first. A user
// who hasn't uploaded keys has none.
func (r *E2EERepository) DeviceNumbers(ctx context.Context, uid string) ([]int, error) {
	rows, err := config.DB.Query(ctx,
		`SELECT device_number FROM user_devices WHERE user_id = $1::uuid ORDER BY device_number`, uid)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var numbers []int
	for rows.Next() {
		var n int
		if err := rows.Scan(&n); err != nil {
			return nil, err
		}
		numbers = append(numbers, n)
	}
	return numbers, rows.Err()
}

// StoreChatCopies saves a direct message sent as one copy per device: the first
// recipient device's copy is the message's content, and the others (the other
// recipient devices and the sender's own other devices) go in message_copies,
// all in one step. Sending the same message ID again changes nothing, so a
// retry after "devices changed" is safe.
func StoreChatCopies(ctx context.Context, msg models.WSMessage, senderDevice, contentDevice int, others []models.MessageCopy) error {
	if msg.MessageID == "" {
		return errors.New("a message with copies needs its ID")
	}
	tx, err := config.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	tag, err := tx.Exec(ctx, `
		INSERT INTO messages (sender_id, receiver_id, content, content_device, id, reply_to_message_id, silent, expires_at, sender_device)
		VALUES ($1::uuid, $2::uuid, $3, $4, $5::uuid, NULLIF($6, '')::uuid, $7, $8::timestamptz, $9)
		ON CONFLICT (id) DO NOTHING`,
		msg.SenderID, msg.ReceiverID, msg.Content, contentDevice, msg.MessageID, msg.ReplyToMessageID, msg.Silent, msg.ExpiresAt, senderDevice)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return nil // already stored: this is a retry
	}
	for _, c := range others {
		if _, err := tx.Exec(ctx, `
			INSERT INTO message_copies (message_id, target_user, target_device, content)
			VALUES ($1::uuid, $2::uuid, $3, $4) ON CONFLICT DO NOTHING`,
			msg.MessageID, c.UserID, c.Device, c.Content); err != nil {
			return err
		}
	}
	return tx.Commit(ctx)
}
