package repository

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/jackc/pgx/v5"
)

type MessageRepository struct{}

func NewMessageRepository() *MessageRepository {
	return &MessageRepository{}
}

// CreateMessage stores a direct message sent from one of the sender's devices.
func (r *MessageRepository) CreateMessage(ctx context.Context, senderID, receiverID, content, replyToID string, senderDevice int) (*models.Message, error) {
	query := `
		INSERT INTO messages (sender_id, receiver_id, content, reply_to_message_id, sender_device)
		VALUES ($1, $2, $3, NULLIF($4, '')::uuid, $5)
		RETURNING id, sender_id, receiver_id, content, reply_to_message_id, created_at;
	`
	var msg models.Message
	err := config.DB.QueryRow(ctx, query, senderID, receiverID, content, replyToID, senderDevice).Scan(
		&msg.ID,
		&msg.SenderID,
		&msg.ReceiverID,
		&msg.Content,
		&msg.ReplyToMessageID,
		&msg.CreatedAt,
	)
	if err != nil {
		return nil, err
	}
	return &msg, nil
}

// visibleToDevice is the SQL condition for a direct message m being one device
// of user $user can read: it has a copy for that device, or it is the copy kept
// as the message's own content (made for the receiver's device content_device),
// or the device sent it. So a device linked later doesn't see older messages.
func visibleToDevice(m, user, device string) string {
	return `(EXISTS (SELECT 1 FROM message_copies c WHERE c.message_id = ` + m + `.id AND c.target_user = ` + user + ` AND c.target_device = ` + device + `)
		OR (` + m + `.receiver_id = ` + user + ` AND ` + m + `.content_device = ` + device + `)
		OR (` + m + `.sender_id = ` + user + ` AND ` + m + `.sender_device = ` + device + `))`
}

// contentForDevice is the SQL for the content a device reads: its own copy if
// there is one, else the message's content.
func contentForDevice(m, user, device string) string {
	return `COALESCE((SELECT c.content FROM message_copies c WHERE c.message_id = ` + m + `.id AND c.target_user = ` + user + ` AND c.target_device = ` + device + `), ` + m + `.content)`
}

// GetChatHistory returns the conversation as one device of userA reads it.
func (r *MessageRepository) GetChatHistory(ctx context.Context, userA string, device int, userB string, before time.Time, limit int) ([]models.Message, error) {
	query := `
		SELECT 
			m.id, m.sender_id, m.sender_device, m.receiver_id, ` + contentForDevice("m", "$1::uuid", "$5") + `, m.created_at,
			(m.is_read AND (m.sender_id <> $1::uuid OR COALESCE((SELECT cp.read_receipts FROM chat_privacy cp WHERE cp.owner_id = m.receiver_id AND cp.peer_id = m.sender_id), (SELECT us.read_receipts FROM user_settings us WHERE us.user_id = m.receiver_id), TRUE))) AS is_read,
			m.edited_at, m.reply_to_message_id,
			q.sender_id AS quoted_sender_id, q.content AS quoted_content, m.deleted_at, m.delivered_at, m.expires_at, m.silent
		FROM messages m
		LEFT JOIN messages q ON m.reply_to_message_id = q.id
		WHERE ((m.sender_id = $1 AND m.receiver_id = $2) OR (m.sender_id = $2 AND m.receiver_id = $1))
		  AND m.group_id IS NULL AND m.created_at < $3
		  AND ` + visibleToDevice("m", "$1::uuid", "$5") + `
		  AND (m.expires_at IS NULL OR m.expires_at > NOW())
		  AND NOT EXISTS (SELECT 1 FROM message_hides h WHERE h.message_id = m.id AND h.user_id = $1::uuid)
		  AND m.created_at > COALESCE(
			(SELECT cleared_at FROM conversation_clears WHERE user_id = $1 AND peer_id = $2),
			'-infinity')
		ORDER BY m.created_at DESC
		LIMIT $4;
	`
	rows, err := config.DB.Query(ctx, query, userA, userB, before, limit, device)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var history []models.Message = []models.Message{}
	for rows.Next() {
		var m models.Message
		var qSender, qContent *string

		err := rows.Scan(&m.ID, &m.SenderID, &m.SenderDevice, &m.ReceiverID, &m.Content, &m.CreatedAt, &m.IsRead, &m.EditedAt, &m.ReplyToMessageID, &qSender, &qContent, &m.DeletedAt, &m.DeliveredAt, &m.ExpiresAt, &m.Silent)
		if err != nil {
			return nil, err
		}

		if m.ReplyToMessageID != nil && qSender != nil && qContent != nil {
			m.QuotedMessage = &models.QuotedMessage{
				ID:       *m.ReplyToMessageID,
				SenderID: *qSender,
				Content:  *qContent,
			}
		}
		history = append(history, m)
	}
	return history, nil
}

func (r *MessageRepository) GetMessagePreview(ctx context.Context, messageID string) (*models.QuotedMessage, error) {
	// A message deleted for everyone has no content left to quote.
	query := `SELECT id, sender_id, content FROM messages WHERE id = $1::uuid AND deleted_at IS NULL AND (expires_at IS NULL OR expires_at > NOW());`
	var q models.QuotedMessage
	err := config.DB.QueryRow(ctx, query, messageID).Scan(&q.ID, &q.SenderID, &q.Content)
	if err != nil {
		return nil, err
	}
	return &q, nil
}

// GetConversations lists the user's chats as one of their devices reads them.
func (r *MessageRepository) GetConversations(ctx context.Context, userID string, device int) ([]models.Conversation, error) {
	query := `
		WITH raw_conversations AS (
			(SELECT DISTINCT ON (CASE WHEN sender_id = $1::uuid THEN receiver_id ELSE sender_id END)
				CASE WHEN sender_id = $1::uuid THEN receiver_id ELSE sender_id END AS chat_user_id,
				'direct' AS type,
				` + contentForDevice("messages", "$1::uuid", "$2") + ` AS content,
				sender_id,
				created_at,
				-- Messages the reader has set not to confirm read don't show as read to the sender.
				(is_read AND (sender_id <> $1::uuid OR COALESCE((SELECT cp.read_receipts FROM chat_privacy cp WHERE cp.owner_id = messages.receiver_id AND cp.peer_id = messages.sender_id), (SELECT us.read_receipts FROM user_settings us WHERE us.user_id = messages.receiver_id), TRUE))) AS is_read,
				NULL::UUID AS group_id,
				deleted_at IS NOT NULL AS deleted
			FROM messages
			WHERE (sender_id = $1::uuid OR receiver_id = $1::uuid) AND group_id IS NULL
			  AND NOT silent
			  AND ` + visibleToDevice("messages", "$1::uuid", "$2") + `
			  AND (expires_at IS NULL OR expires_at > NOW())
			  AND NOT EXISTS (SELECT 1 FROM message_hides h WHERE h.message_id = messages.id AND h.user_id = $1::uuid)
			  AND created_at > COALESCE(
				(SELECT cleared_at FROM conversation_clears cc
				 WHERE cc.user_id = $1::uuid
				   AND cc.peer_id = CASE WHEN sender_id = $1::uuid THEN receiver_id ELSE sender_id END),
				'-infinity')
			ORDER BY CASE WHEN sender_id = $1::uuid THEN receiver_id ELSE sender_id END, created_at DESC)

			UNION ALL

			(SELECT DISTINCT ON (m.group_id)
				NULL::UUID AS chat_user_id,
				'group' AS type,
				m.content,
				m.sender_id,
				m.created_at,
				FALSE AS is_read,
				m.group_id,
				m.deleted_at IS NOT NULL AS deleted
			FROM messages m
			JOIN group_members gm ON m.group_id = gm.group_id
			WHERE gm.user_id = $1::uuid
			  AND NOT m.silent
			  AND (m.expires_at IS NULL OR m.expires_at > NOW())
			  AND NOT EXISTS (SELECT 1 FROM message_hides h WHERE h.message_id = m.id AND h.user_id = $1::uuid)
			  AND m.created_at > COALESCE(
				(SELECT cleared_at FROM conversation_clears cc
				 WHERE cc.user_id = $1::uuid AND cc.group_id = m.group_id),
				'-infinity')
			ORDER BY m.group_id, m.created_at DESC)
		),
		dm_unread AS (
			SELECT sender_id, COUNT(*) AS count
			FROM messages
			WHERE receiver_id = $1::uuid AND is_read = FALSE AND group_id IS NULL
			  AND NOT silent AND deleted_at IS NULL
			  AND ` + visibleToDevice("messages", "$1::uuid", "$2") + `
			  AND (expires_at IS NULL OR expires_at > NOW())
			  AND NOT EXISTS (SELECT 1 FROM message_hides h WHERE h.message_id = messages.id AND h.user_id = $1::uuid)
			  AND created_at > COALESCE(
				(SELECT cleared_at FROM conversation_clears cc
				 WHERE cc.user_id = $1::uuid AND cc.peer_id = sender_id),
				'-infinity')
			GROUP BY sender_id
		),
		group_unread AS (
			SELECT m.group_id, COUNT(*) AS count
			FROM messages m
			JOIN group_members gm ON m.group_id = gm.group_id
			WHERE gm.user_id = $1::uuid AND m.created_at > gm.last_read_at AND m.sender_id != $1::uuid
			  AND NOT m.silent AND m.deleted_at IS NULL
			  AND (m.expires_at IS NULL OR m.expires_at > NOW())
			  AND NOT EXISTS (SELECT 1 FROM message_hides h WHERE h.message_id = m.id AND h.user_id = $1::uuid)
			  AND m.created_at > COALESCE(
				(SELECT cleared_at FROM conversation_clears cc
				 WHERE cc.user_id = $1::uuid AND cc.group_id = m.group_id),
				'-infinity')
			GROUP BY m.group_id
		)
		SELECT 
			COALESCE(rc.chat_user_id::TEXT, rc.group_id::TEXT, '') AS id,
			COALESCE(rc.type, 'direct') AS type,
			COALESCE(u.username, g.name, 'Unknown Channel') AS name,
			COALESCE(u.display_name, '') AS display_name,
			COALESCE(rc.content, '') AS last_message,
			COALESCE(rc.created_at, NOW()) AS last_message_time,
			COALESCE(rc.sender_id::TEXT, '') AS sender_id,
			COALESCE(
				CASE 
					WHEN rc.type = 'direct' THEN rc.is_read
					ELSE (rc.created_at <= gm2.last_read_at)
				END, 
				FALSE
			) AS is_read,
			CASE 
				WHEN rc.type = 'direct' THEN COALESCE(du.count, 0)::INT
				ELSE COALESCE(gu.count, 0)::INT
			END AS unread_count,
			COALESCE(rc.deleted, FALSE) AS last_message_deleted,
			(rc.type = 'direct' AND EXISTS (
				SELECT 1 FROM message_requests q
				WHERE q.recipient_id = $1::uuid AND q.sender_id = rc.chat_user_id
			)) AS is_request
		FROM raw_conversations rc
		LEFT JOIN users u ON rc.chat_user_id = u.id
		LEFT JOIN groups g ON rc.group_id = g.id
		LEFT JOIN dm_unread du ON rc.chat_user_id = du.sender_id
		LEFT JOIN group_unread gu ON rc.group_id = gu.group_id
		LEFT JOIN group_members gm2 ON gm2.group_id = rc.group_id AND gm2.user_id = $1::uuid
		ORDER BY last_message_time DESC;
	`

	rows, err := config.DB.Query(ctx, query, userID, device)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var list []models.Conversation = []models.Conversation{}
	for rows.Next() {
		var c models.Conversation
		err := rows.Scan(
			&c.ID,
			&c.Type,
			&c.Name,
			&c.DisplayName,
			&c.LastMessage,
			&c.LastMessageTime,
			&c.SenderID,
			&c.IsRead,
			&c.UnreadCount,
			&c.LastMessageDeleted,
			&c.IsRequest,
		)
		if err != nil {
			return nil, err
		}
		list = append(list, c)
	}
	return list, nil
}

func (r *MessageRepository) MarkAsRead(ctx context.Context, receiverID, senderID string) error {
	query := `
		UPDATE messages
		SET is_read = TRUE, delivered_at = COALESCE(delivered_at, NOW())
		WHERE receiver_id = $1 AND sender_id = $2 AND is_read = FALSE;
	`
	_, err := config.DB.Exec(ctx, query, receiverID, senderID)
	return err
}

func (r *MessageRepository) UpdateGroupLastRead(ctx context.Context, groupID, userID string) error {
	query := `
		UPDATE group_members 
		SET last_read_at = CURRENT_TIMESTAMP 
		WHERE group_id = $1 AND user_id = $2;
	`
	_, err := config.DB.Exec(ctx, query, groupID, userID)
	return err
}

func (r *MessageRepository) GetMessageByID(ctx context.Context, id string) (*models.Message, error) {
	query := `
		SELECT id, sender_id, COALESCE(receiver_id::text, '') as receiver_id, COALESCE(group_id::text, '') as group_id, 
		       content, created_at, edited_at, reply_to_message_id, deleted_at
		FROM messages 
		WHERE id = $1::uuid;
	`
	var msg models.Message
	err := config.DB.QueryRow(ctx, query, id).Scan(
		&msg.ID,
		&msg.SenderID,
		&msg.ReceiverID,
		&msg.GroupID,
		&msg.Content,
		&msg.CreatedAt,
		&msg.EditedAt,
		&msg.ReplyToMessageID,
		&msg.DeletedAt,
	)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, err
		}
		return nil, fmt.Errorf("db error: %w", err)
	}
	return &msg, nil
}

func (r *MessageRepository) UpdateMessage(ctx context.Context, id, content string) (*models.Message, error) {
	query := `
		UPDATE messages 
		SET content = $1, edited_at = NOW() 
		WHERE id = $2::uuid 
		RETURNING id, sender_id, COALESCE(receiver_id::text, '') as receiver_id, COALESCE(group_id::text, '') as group_id, 
		          content, created_at, edited_at, reply_to_message_id;
	`
	var msg models.Message
	err := config.DB.QueryRow(ctx, query, content, id).Scan(
		&msg.ID,
		&msg.SenderID,
		&msg.ReceiverID,
		&msg.GroupID,
		&msg.Content,
		&msg.CreatedAt,
		&msg.EditedAt,
		&msg.ReplyToMessageID,
	)
	if err != nil {
		return nil, err
	}
	return &msg, nil
}

var (
	// ErrMessageNotFound is returned for a message that doesn't exist, that
	// you can't see, or that was already deleted for everyone.
	ErrMessageNotFound = errors.New("message not found")

	// ErrNotYourMessage is returned when deleting someone else's message for
	// everyone.
	ErrNotYourMessage = errors.New("not your message")
)

// DeleteForEveryone removes a message from both sides: the content is cleared
// and the message is marked deleted, but the row stays so history keeps its
// order. Only the sender can, and at any time. It returns the message as it
// is now (without its content) so the other people can be told.
func (r *MessageRepository) DeleteForEveryone(ctx context.Context, userID, messageID string) (*models.Message, error) {
	query := `
		UPDATE messages
		SET content = '', deleted_at = NOW(), edited_at = NULL
		WHERE id = $1::uuid AND sender_id = $2::uuid AND deleted_at IS NULL
		RETURNING id, sender_id, COALESCE(receiver_id::text, ''), COALESCE(group_id::text, ''),
		          created_at, deleted_at, reply_to_message_id;
	`
	var msg models.Message
	err := config.DB.QueryRow(ctx, query, messageID, userID).Scan(
		&msg.ID, &msg.SenderID, &msg.ReceiverID, &msg.GroupID,
		&msg.CreatedAt, &msg.DeletedAt, &msg.ReplyToMessageID,
	)
	if err == nil {
		// The other devices' copies go too, or the ciphertext would stay.
		if _, derr := config.DB.Exec(ctx, `DELETE FROM message_copies WHERE message_id = $1::uuid`, messageID); derr != nil {
			return nil, derr
		}
		return &msg, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return nil, err
	}

	// Nothing changed: say whether it isn't theirs or isn't there.
	existing, lookupErr := r.GetMessageByID(ctx, messageID)
	if lookupErr != nil || existing.DeletedAt != nil {
		return nil, ErrMessageNotFound
	}
	if existing.SenderID != userID {
		return nil, ErrNotYourMessage
	}
	return nil, ErrMessageNotFound
}

// HideForMe removes a message from the caller's own view: their history,
// conversation list and unread counts. Everyone else still sees it. The
// caller has to be able to see the message (sent it, received it, or be in
// its group), or it is reported as not found.
func (r *MessageRepository) HideForMe(ctx context.Context, userID, messageID string) error {
	query := `
		INSERT INTO message_hides (user_id, message_id)
		SELECT $1::uuid, m.id
		FROM messages m
		WHERE m.id = $2::uuid
		  AND (m.sender_id = $1::uuid
		       OR m.receiver_id = $1::uuid
		       OR EXISTS (SELECT 1 FROM group_members gm WHERE gm.group_id = m.group_id AND gm.user_id = $1::uuid))
		ON CONFLICT DO NOTHING;
	`
	if _, err := config.DB.Exec(ctx, query, userID, messageID); err != nil {
		return err
	}
	// ON CONFLICT also swallows a repeat, so check it is there afterwards.
	var hidden bool
	err := config.DB.QueryRow(ctx,
		`SELECT EXISTS (SELECT 1 FROM message_hides WHERE user_id = $1::uuid AND message_id = $2::uuid)`,
		userID, messageID).Scan(&hidden)
	if err != nil {
		return err
	}
	if !hidden {
		return ErrMessageNotFound
	}
	return nil
}

// MarkDelivered records that direct messages reached their recipient's phone.
// Only messages sent to receiverID count (so never a group's, which have no
// receiver), and each only once.
// It returns the messages that were newly marked, by sender, so each sender
// can be told, and the time they were marked.
func (r *MessageRepository) MarkDelivered(ctx context.Context, receiverID string, ids []string) (map[string][]string, time.Time, error) {
	rows, err := config.DB.Query(ctx, `
		UPDATE messages
		SET delivered_at = NOW()
		WHERE id = ANY($1::uuid[]) AND receiver_id = $2::uuid AND delivered_at IS NULL
		  -- A request isn't acknowledged to its sender until it is accepted.
		  AND NOT EXISTS (
			SELECT 1 FROM message_requests q
			WHERE q.recipient_id = messages.receiver_id AND q.sender_id = messages.sender_id
		  )
		RETURNING id::text, sender_id::text, delivered_at;
	`, ids, receiverID)
	if err != nil {
		return nil, time.Time{}, err
	}
	defer rows.Close()

	bySender := map[string][]string{}
	var at time.Time
	for rows.Next() {
		var id, sender string
		if err := rows.Scan(&id, &sender, &at); err != nil {
			return nil, time.Time{}, err
		}
		bySender[sender] = append(bySender[sender], id)
	}
	return bySender, at, rows.Err()
}

// UndeliveredFrom returns the newest messages sender sent to receiver that
// haven't been marked delivered, up to limit.
func (r *MessageRepository) UndeliveredFrom(ctx context.Context, receiverID, senderID string, limit int) ([]string, error) {
	rows, err := config.DB.Query(ctx, `
		SELECT id::text FROM messages
		WHERE receiver_id = $1::uuid AND sender_id = $2::uuid
		  AND group_id IS NULL AND delivered_at IS NULL AND NOT silent
		ORDER BY created_at DESC
		LIMIT $3`, receiverID, senderID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}
