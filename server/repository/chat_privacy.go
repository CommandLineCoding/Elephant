package repository

import (
	"context"
	"errors"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/jackc/pgx/v5"
)

// ChatPrivacy is what one person lets one other person see of them. A nil
// field means the global setting applies.
type ChatPrivacy struct {
	UserID       string  `json:"user_id"`
	OnlineStatus *string `json:"online_status"`
	ReadReceipts *bool   `json:"read_receipts"`
	Typing       *bool   `json:"typing"`
}

// Empty reports whether nothing is overridden.
func (c ChatPrivacy) Empty() bool {
	return c.OnlineStatus == nil && c.ReadReceipts == nil && c.Typing == nil
}

type ChatPrivacyRepository struct{}

func NewChatPrivacyRepository() *ChatPrivacyRepository { return &ChatPrivacyRepository{} }

// Get returns owner's override for peer, or nil if there is none.
func (r *ChatPrivacyRepository) Get(ctx context.Context, ownerID, peerID string) (*ChatPrivacy, error) {
	c := ChatPrivacy{UserID: peerID}
	err := config.DB.QueryRow(ctx, `
		SELECT online_status, read_receipts, typing FROM chat_privacy
		WHERE owner_id = $1::uuid AND peer_id = $2::uuid;
	`, ownerID, peerID).Scan(&c.OnlineStatus, &c.ReadReceipts, &c.Typing)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &c, nil
}

// ForOwner returns every override owner has set, keyed by the peer's ID.
func (r *ChatPrivacyRepository) ForOwner(ctx context.Context, ownerID string) (map[string]ChatPrivacy, error) {
	rows, err := config.DB.Query(ctx, `
		SELECT peer_id::text, online_status, read_receipts, typing FROM chat_privacy
		WHERE owner_id = $1::uuid;
	`, ownerID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]ChatPrivacy{}
	for rows.Next() {
		var c ChatPrivacy
		if err := rows.Scan(&c.UserID, &c.OnlineStatus, &c.ReadReceipts, &c.Typing); err != nil {
			return nil, err
		}
		out[c.UserID] = c
	}
	return out, rows.Err()
}

// Set replaces owner's override for peer with c. An empty c removes it.
func (r *ChatPrivacyRepository) Set(ctx context.Context, ownerID, peerID string, c ChatPrivacy) error {
	if c.Empty() {
		return r.Delete(ctx, ownerID, peerID)
	}
	_, err := config.DB.Exec(ctx, `
		INSERT INTO chat_privacy (owner_id, peer_id, online_status, read_receipts, typing)
		VALUES ($1::uuid, $2::uuid, $3, $4, $5)
		ON CONFLICT (owner_id, peer_id) DO UPDATE SET
			online_status = EXCLUDED.online_status,
			read_receipts = EXCLUDED.read_receipts,
			typing        = EXCLUDED.typing,
			updated_at    = NOW();
	`, ownerID, peerID, c.OnlineStatus, c.ReadReceipts, c.Typing)
	return err
}

// Delete removes owner's override for peer, if there is one.
func (r *ChatPrivacyRepository) Delete(ctx context.Context, ownerID, peerID string) error {
	_, err := config.DB.Exec(ctx, `
		DELETE FROM chat_privacy WHERE owner_id = $1::uuid AND peer_id = $2::uuid;
	`, ownerID, peerID)
	return err
}

// ListForOwner returns owner's overrides as a list, for the app.
func (r *ChatPrivacyRepository) ListForOwner(ctx context.Context, ownerID string) ([]ChatPrivacy, error) {
	m, err := r.ForOwner(ctx, ownerID)
	if err != nil {
		return nil, err
	}
	out := make([]ChatPrivacy, 0, len(m))
	for _, c := range m {
		out = append(out, c)
	}
	return out, nil
}
