package repository

import (
	"context"
	"errors"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/jackc/pgx/v5"
)

type RefreshTokenRepository struct{}

func NewRefreshTokenRepository() *RefreshTokenRepository {
	return &RefreshTokenRepository{}
}

// Session is one signed-in device: a refresh token that is rotated, with the
// same ID, each time it is used.
type Session struct {
	ID         string    `json:"id"`
	DeviceName string    `json:"device_name"`
	StartedAt  time.Time `json:"started_at"`
	LastUsedAt time.Time `json:"last_used_at"`
}

// StoreToken records a refresh token for a brand new session.
func (r *RefreshTokenRepository) StoreToken(ctx context.Context, userID, tokenHash string, expiresAt time.Time) error {
	return r.StoreSessionToken(ctx, userID, "", "", tokenHash, expiresAt)
}

// StoreSessionToken records the refresh token of a new session. sessionID is
// the ID the access token already carries; empty lets the database pick one.
func (r *RefreshTokenRepository) StoreSessionToken(ctx context.Context, userID, sessionID, deviceName, tokenHash string, expiresAt time.Time) error {
	return r.StoreDeviceSessionToken(ctx, userID, sessionID, deviceName, tokenHash, expiresAt, 1)
}

// StoreDeviceSessionToken is StoreSessionToken for a session that belongs to
// one of the account's devices (user_devices.device_number).
func (r *RefreshTokenRepository) StoreDeviceSessionToken(ctx context.Context, userID, sessionID, deviceName, tokenHash string, expiresAt time.Time, device int) error {
	query := `
		INSERT INTO refresh_tokens (user_id, token_hash, expires_at, session_id, device_name, device_number)
		VALUES ($1, $2, $3, COALESCE(NULLIF($4, '')::uuid, gen_random_uuid()), $5, $6);
	`
	_, err := config.DB.Exec(ctx, query, userID, tokenHash, expiresAt, sessionID, deviceName, device)
	return err
}

func (r *RefreshTokenRepository) DeleteToken(ctx context.Context, tokenHash string) error {
	query := `DELETE FROM refresh_tokens WHERE token_hash = $1;`
	_, err := config.DB.Exec(ctx, query, tokenHash)
	return err
}

func (r *RefreshTokenRepository) GetValidTokenUser(ctx context.Context, tokenHash string) (string, error) {
	userID, _, err := r.GetValidToken(ctx, tokenHash)
	return userID, err
}

// GetValidToken returns the user and the session of a refresh token that has
// not expired or been signed out.
func (r *RefreshTokenRepository) GetValidToken(ctx context.Context, tokenHash string) (userID, sessionID string, err error) {
	query := `
		SELECT user_id::text, session_id::text FROM refresh_tokens
		WHERE token_hash = $1 AND expires_at > NOW();
	`
	err = config.DB.QueryRow(ctx, query, tokenHash).Scan(&userID, &sessionID)
	return userID, sessionID, err
}

// Rotate swaps a used refresh token for the next one in the same session,
// keeping when the session started, which device it belongs to and its
// device name (a non-empty deviceName replaces it). It does nothing and returns false if the old token
// is gone, for example because it was signed out a moment ago or used twice.
func (r *RefreshTokenRepository) Rotate(ctx context.Context, oldHash, newHash string, expiresAt time.Time, deviceName string) (bool, error) {
	tx, err := config.DB.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var userID, sessionID, oldName string
	var startedAt time.Time
	var device int
	err = tx.QueryRow(ctx, `
		DELETE FROM refresh_tokens
		WHERE token_hash = $1 AND expires_at > NOW()
		RETURNING user_id::text, session_id::text, device_name, started_at, device_number;
	`, oldHash).Scan(&userID, &sessionID, &oldName, &startedAt, &device)
	if err == pgx.ErrNoRows {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if deviceName == "" {
		deviceName = oldName
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO refresh_tokens (user_id, token_hash, expires_at, session_id, device_name, started_at, last_used_at, device_number)
		VALUES ($1::uuid, $2, $3, $4::uuid, $5, $6, NOW(), $7);
	`, userID, newHash, expiresAt, sessionID, deviceName, startedAt, device); err != nil {
		return false, err
	}
	return true, tx.Commit(ctx)
}

// ListSessions returns a user's signed-in devices, most recently used first.
func (r *RefreshTokenRepository) ListSessions(ctx context.Context, userID string) ([]Session, error) {
	rows, err := config.DB.Query(ctx, `
		SELECT session_id::text, device_name, started_at, last_used_at
		FROM refresh_tokens
		WHERE user_id = $1::uuid AND expires_at > NOW()
		ORDER BY last_used_at DESC, started_at DESC;
	`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := []Session{}
	for rows.Next() {
		var s Session
		if err := rows.Scan(&s.ID, &s.DeviceName, &s.StartedAt, &s.LastUsedAt); err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, rows.Err()
}

// SessionActive reports whether a session still exists. A session that was
// signed out, or whose token ran out, is not active.
func (r *RefreshTokenRepository) SessionActive(ctx context.Context, userID, sessionID string) (bool, error) {
	active, _, err := r.ActiveSession(ctx, userID, sessionID)
	return active, err
}

// ActiveSession is SessionActive that also says which of the account's devices
// (user_devices.device_number) the session belongs to. A session that isn't
// active, or an empty ID (a token from before sessions), is device 1.
func (r *RefreshTokenRepository) ActiveSession(ctx context.Context, userID, sessionID string) (active bool, device int, err error) {
	if sessionID == "" {
		return false, 1, nil
	}
	err = config.DB.QueryRow(ctx, `
		SELECT device_number FROM refresh_tokens
		WHERE user_id = $1::uuid AND session_id = $2::uuid AND expires_at > NOW();
	`, userID, sessionID).Scan(&device)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, 1, nil
	}
	return err == nil, device, err
}

// SessionDevice is the device a session belongs to: device 1 for a token from
// before sessions or one that no longer exists.
func (r *RefreshTokenRepository) SessionDevice(ctx context.Context, userID, sessionID string) (int, error) {
	_, device, err := r.ActiveSession(ctx, userID, sessionID)
	return device, err
}

// DeleteSession signs one of a user's devices out. It reports whether there
// was such a session.
func (r *RefreshTokenRepository) DeleteSession(ctx context.Context, userID, sessionID string) (bool, error) {
	tag, err := config.DB.Exec(ctx,
		`DELETE FROM refresh_tokens WHERE user_id = $1::uuid AND session_id = $2::uuid;`, userID, sessionID)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// DeleteOtherSessions signs out every device of the user except keepSessionID
// and returns the sessions it ended.
func (r *RefreshTokenRepository) DeleteOtherSessions(ctx context.Context, userID, keepSessionID string) ([]string, error) {
	rows, err := config.DB.Query(ctx, `
		DELETE FROM refresh_tokens
		WHERE user_id = $1::uuid AND session_id <> $2::uuid
		RETURNING session_id::text;
	`, userID, keepSessionID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var ended []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ended = append(ended, id)
	}
	return ended, rows.Err()
}
