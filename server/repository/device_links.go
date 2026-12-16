package repository

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/jackc/pgx/v5"
)

const (
	// MaxDevices is how many devices an account can have.
	MaxDevices = 5
	// LinkLifetime is how long a device has to be approved after it asks.
	LinkLifetime = 5 * time.Minute
	// approvedWindow is how long an approved device has to collect its login.
	approvedWindow = 2 * time.Minute
	// maxPendingLinks is how many devices can be waiting for approval at once,
	// across the whole server. Asking needs no sign-in, so this bounds the rows
	// anyone can make.
	maxPendingLinks = 2000
	// highestDeviceNumber is the last device number an account can be given.
	// Numbers are not reused, so an account can link this many devices in all.
	highestDeviceNumber = 255
)

var (
	// ErrNoSuchLink means there is no such request: it never existed, it was
	// approved already, or it has run out.
	ErrNoSuchLink = errors.New("no such link request")
	// ErrLinkGone means the request was collected or ran out.
	ErrLinkGone = errors.New("link request is over")
	// ErrDeviceLimit means the account already has as many devices as it can.
	ErrDeviceLimit = errors.New("the account has the most devices it can have")
	// ErrTooManyLinks means too many devices are waiting for approval.
	ErrTooManyLinks = errors.New("too many link requests")
)

// LinkRequest is what a new device sends when it asks to be linked: its name
// and its public keys, as a device uploads them.
type LinkRequest struct {
	Name           string
	IdentityKey    string
	SignedPrekey   string
	Signature      string
	OneTimePrekeys []models.OneTimeKeyReq
	Features       []string
}

// LinkView is what an approving device is shown.
type LinkView struct {
	Name        string    `json:"name"`
	IdentityKey string    `json:"identity_key"`
	CreatedAt   time.Time `json:"created_at"`
	ExpiresAt   time.Time `json:"expires_at"`
}

// CreateLink records a device that wants to be linked. It has no account yet.
// secretHash is the hash of the secret only that device knows.
func (r *E2EERepository) CreateLink(ctx context.Context, req LinkRequest, secretHash string) (id string, expires time.Time, err error) {
	var waiting int
	if err := config.DB.QueryRow(ctx,
		`SELECT count(*) FROM pending_devices WHERE approved_at IS NULL AND expires_at > NOW()`).Scan(&waiting); err != nil {
		return "", time.Time{}, err
	}
	if waiting >= maxPendingLinks {
		return "", time.Time{}, ErrTooManyLinks
	}

	prekeys, err := json.Marshal(req.OneTimePrekeys)
	if err != nil {
		return "", time.Time{}, err
	}
	err = config.DB.QueryRow(ctx, `
		INSERT INTO pending_devices (name, identity_key, signed_prekey, signed_prekey_signature,
			one_time_prekeys, features, secret_hash, expires_at)
		VALUES ($1, $2, $3, $4, $5::jsonb, $6::text[], $7, $8)
		RETURNING id::text, expires_at`,
		req.Name, req.IdentityKey, req.SignedPrekey, req.Signature, string(prekeys),
		CleanFeatures(req.Features), secretHash, time.Now().Add(LinkLifetime)).Scan(&id, &expires)
	return id, expires, err
}

// GetLink returns a request that is still waiting for approval.
func (r *E2EERepository) GetLink(ctx context.Context, id string) (*LinkView, error) {
	var v LinkView
	err := config.DB.QueryRow(ctx, `
		SELECT name, identity_key, created_at, expires_at FROM pending_devices
		WHERE id = $1::uuid AND approved_at IS NULL AND expires_at > NOW()`, id).
		Scan(&v.Name, &v.IdentityKey, &v.CreatedAt, &v.ExpiresAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrNoSuchLink
	}
	return &v, err
}

// ApproveLink makes the waiting device a device of the account and returns its
// number. It happens once: a request can't be approved twice or after it ran
// out, and two approvals at the same moment can't take the account past its
// limit. The device's public keys go in as it sent them, which is what the
// person approving was shown.
func (r *E2EERepository) ApproveLink(ctx context.Context, uid, id string) (int, error) {
	tx, err := config.DB.Begin(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback(ctx)

	// Locking the account serialises its approvals and removals.
	var next int
	if err := tx.QueryRow(ctx, `SELECT next_device_number FROM users WHERE id = $1::uuid FOR UPDATE`, uid).Scan(&next); err != nil {
		return 0, err
	}
	var have int
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM user_devices WHERE user_id = $1::uuid`, uid).Scan(&have); err != nil {
		return 0, err
	}
	if have >= MaxDevices || next > highestDeviceNumber {
		return 0, ErrDeviceLimit
	}

	var name, identityKey, signedPrekey, signature, prekeys string
	var features []string
	err = tx.QueryRow(ctx, `
		UPDATE pending_devices
		SET user_id = $1::uuid, device_number = $2, approved_at = NOW(), expires_at = $4
		WHERE id = $3::uuid AND approved_at IS NULL AND expires_at > NOW()
		RETURNING name, identity_key, signed_prekey, signed_prekey_signature, one_time_prekeys::text, features`,
		uid, next, id, time.Now().Add(approvedWindow)).Scan(&name, &identityKey, &signedPrekey, &signature, &prekeys, &features)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, ErrNoSuchLink
	}
	if err != nil {
		return 0, err
	}

	if _, err := tx.Exec(ctx, `UPDATE users SET next_device_number = $2 WHERE id = $1::uuid`, uid, next+1); err != nil {
		return 0, err
	}
	deviceID := DeviceIDFor(next)
	if _, err := tx.Exec(ctx, `
		INSERT INTO user_devices (user_id, device_id, device_number, name, identity_key, signed_prekey, signed_prekey_signature, features)
		VALUES ($1::uuid, $2, $3, $4, $5, $6, $7, $8::text[])`,
		uid, deviceID, next, name, identityKey, signedPrekey, signature, features); err != nil {
		return 0, err
	}

	var otps []models.OneTimeKeyReq
	if err := json.Unmarshal([]byte(prekeys), &otps); err != nil {
		return 0, err
	}
	for _, k := range otps {
		if _, err := tx.Exec(ctx, `INSERT INTO one_time_prekeys (user_id, device_id, key_id, key_content) VALUES ($1::uuid, $2, $3, $4)`,
			uid, deviceID, k.ID, k.Content); err != nil {
			return 0, err
		}
	}
	return next, tx.Commit(ctx)
}

// LinkState is where a request is, as the device that made it sees it.
type LinkState int

const (
	// LinkWaiting means nobody has approved it yet.
	LinkWaiting LinkState = iota
	// LinkApproved means it was approved and the device just collected it.
	LinkApproved
)

// CollectLink is how the new device learns what happened to its request. It
// needs the secret the device made, and the answer is the same whether the
// request never existed or the secret is wrong (ErrNoSuchLink). A request that
// was approved gives its account and device number **once**, to whoever polls
// first: LinkApproved with the device's account, number and name. A request
// that ran out or was already collected is ErrLinkGone.
func (r *E2EERepository) CollectLink(ctx context.Context, id, secretHash string) (LinkState, string, int, string, error) {
	var uid, name string
	var number int
	err := config.DB.QueryRow(ctx, `
		UPDATE pending_devices SET collected_at = NOW()
		WHERE id = $1::uuid AND secret_hash = $2 AND approved_at IS NOT NULL AND collected_at IS NULL AND expires_at > NOW()
		RETURNING user_id::text, device_number, name`, id, secretHash).Scan(&uid, &number, &name)
	if err == nil {
		return LinkApproved, uid, number, name, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return LinkWaiting, "", 0, "", err
	}

	var approved, collected, live bool
	err = config.DB.QueryRow(ctx, `
		SELECT approved_at IS NOT NULL, collected_at IS NOT NULL, expires_at > NOW()
		FROM pending_devices WHERE id = $1::uuid AND secret_hash = $2`, id, secretHash).Scan(&approved, &collected, &live)
	if errors.Is(err, pgx.ErrNoRows) {
		return LinkWaiting, "", 0, "", ErrNoSuchLink
	}
	if err != nil {
		return LinkWaiting, "", 0, "", err
	}
	if collected || !live {
		return LinkWaiting, "", 0, "", ErrLinkGone
	}
	return LinkWaiting, "", 0, "", nil
}

// UncollectLink undoes CollectLink when the login couldn't be made, so the
// device can ask again.
func (r *E2EERepository) UncollectLink(ctx context.Context, id string) error {
	_, err := config.DB.Exec(ctx, `UPDATE pending_devices SET collected_at = NULL WHERE id = $1::uuid`, id)
	return err
}

// DeleteExpiredLinks removes requests that ran out. A device that was approved
// but never collected its login is taken off the account too (it can't be
// used, and would count towards the limit), though its number stays used.
func (r *CleanupRepository) DeleteExpiredLinks(ctx context.Context, limit int) (int64, error) {
	tx, err := config.DB.Begin(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback(ctx)

	if _, err := tx.Exec(ctx, `
		DELETE FROM user_devices d USING (
			SELECT user_id, device_number FROM pending_devices
			WHERE approved_at IS NOT NULL AND collected_at IS NULL AND expires_at < NOW() LIMIT $1
		) p WHERE d.user_id = p.user_id AND d.device_number = p.device_number`, limit); err != nil {
		return 0, err
	}
	tag, err := tx.Exec(ctx, `
		DELETE FROM pending_devices
		WHERE id IN (SELECT id FROM pending_devices WHERE expires_at < NOW() LIMIT $1)`, limit)
	if err != nil {
		return 0, err
	}
	return tag.RowsAffected(), tx.Commit(ctx)
}
