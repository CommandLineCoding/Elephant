package repository

import (
	"context"
	"errors"
	"strconv"
	"strings"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/jackc/pgx/v5"
)

// MainDevice is the id of the one device every account has had so far. It is
// device number 1.
const MainDevice = "main"

// ErrBadDeviceID means a device id isn't one this account can have: either it
// isn't "main" or "d<number>", or the number was never handed out.
var ErrBadDeviceID = errors.New("not a device of this account")

// DeviceIDFor is the id of the device with this number: "main" for the first
// and "d<number>" for the others.
func DeviceIDFor(number int) string {
	if number <= 1 {
		return MainDevice
	}
	return "d" + strconv.Itoa(number)
}

// DeviceNumberOf is the number of the device with this id, and false if the id
// isn't one DeviceIDFor makes.
func DeviceNumberOf(id string) (int, bool) {
	if id == MainDevice {
		return 1, true
	}
	n, err := strconv.Atoi(strings.TrimPrefix(id, "d"))
	if !strings.HasPrefix(id, "d") || err != nil || n < 2 || n > 255 || DeviceIDFor(n) != id {
		return 0, false
	}
	return n, true
}

type E2EERepository struct{}

func NewE2EERepository() *E2EERepository {
	return &E2EERepository{}
}

func (r *E2EERepository) SaveDeviceKeys(ctx context.Context, uid string, req models.UploadKeysReq) error {
	tx, err := config.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	var existingKey string
	checkQuery := `SELECT identity_key FROM user_devices WHERE user_id = $1::uuid AND device_id = $2;`
	known := tx.QueryRow(ctx, checkQuery, uid, req.DeviceID).Scan(&existingKey) == nil

	// A device's number is in its id. A device other than the first can only
	// have a number the account has been given (when a device was approved), so
	// keys can't be uploaded for a device that was never linked.
	number, ok := DeviceNumberOf(req.DeviceID)
	if !ok {
		return ErrBadDeviceID
	}
	if !known && number > 1 {
		var issued bool
		if err := tx.QueryRow(ctx, `SELECT next_device_number > $2 FROM users WHERE id = $1::uuid`, uid, number).Scan(&issued); err != nil {
			return err
		}
		if !issued {
			return ErrBadDeviceID
		}
	}

	deviceQuery := `
		INSERT INTO user_devices (user_id, device_id, device_number, identity_key, signed_prekey, signed_prekey_signature, features, updated_at)
		VALUES ($1::uuid, $2, $7, $3, $4, $5, $6::text[], NOW())
		ON CONFLICT (user_id, device_id) 
		DO UPDATE SET identity_key = $3, signed_prekey = $4, signed_prekey_signature = $5, features = $6::text[], updated_at = NOW();
	`
	_, err = tx.Exec(ctx, deviceQuery, uid, req.DeviceID, req.IdentityKey, req.SignedPrekey, req.Signature, CleanFeatures(req.Features), number)
	if err != nil {
		return err
	}

	if existingKey != req.IdentityKey {
		invalidateQuery := `
			UPDATE user_verifications 
			SET is_verified = FALSE, updated_at = NOW() 
			WHERE verified_user_id = $1::uuid;
		`
		_, err = tx.Exec(ctx, invalidateQuery, uid)
		if err != nil {
			return err
		}
	}

	// A new identity key (the app was reinstalled or its data cleared) makes the
	// device's old one-time prekeys useless: a session started with one of them
	// can't be read by the new install. They are dropped before the new ones are
	// stored, so nobody is handed a stale one.
	if known && existingKey != req.IdentityKey {
		if _, err = tx.Exec(ctx, `DELETE FROM one_time_prekeys WHERE user_id = $1::uuid AND device_id = $2`, uid, req.DeviceID); err != nil {
			return err
		}
	}

	if len(req.OneTimePrekeys) > 0 {
		otpQuery := `INSERT INTO one_time_prekeys (user_id, device_id, key_id, key_content) VALUES ($1::uuid, $2, $3, $4);`
		for _, k := range req.OneTimePrekeys {
			_, err = tx.Exec(ctx, otpQuery, uid, req.DeviceID, k.ID, k.Content)
			if err != nil {
				return err
			}
		}
	}

	return tx.Commit(ctx)
}

func (r *E2EERepository) FetchBundle(ctx context.Context, targetUID, deviceID string) (*models.PrekeyBundle, error) {
	tx, err := config.DB.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)

	baseQuery := `
		SELECT device_number, identity_key, signed_prekey, signed_prekey_signature 
		FROM user_devices 
		WHERE user_id = $1::uuid AND device_id = $2;
	`
	var b models.PrekeyBundle
	b.UserID = targetUID
	b.DeviceID = deviceID

	err = tx.QueryRow(ctx, baseQuery, targetUID, deviceID).Scan(&b.DeviceNumber, &b.IdentityKey, &b.SignedPrekey, &b.Signature)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errors.New("device keys not found for target identity profile")
		}
		return nil, err
	}

	takeOneTimePrekey(ctx, tx, &b)

	if err := tx.Commit(ctx); err != nil {
		return nil, err
	}

	return &b, nil
}

// takeOneTimePrekey adds one of the device's one-time prekeys to the bundle and
// deletes it, so no one else gets it. A device that has run out has none, and
// the bundle works without.
func takeOneTimePrekey(ctx context.Context, tx pgx.Tx, b *models.PrekeyBundle) {
	otpQuery := `
		DELETE FROM one_time_prekeys 
		WHERE id = (
			SELECT id FROM one_time_prekeys 
			WHERE user_id = $1::uuid AND device_id = $2 
			LIMIT 1
		) 
		RETURNING key_id, key_content;
	`
	var otpID int
	var otpBody string
	if err := tx.QueryRow(ctx, otpQuery, b.UserID, b.DeviceID).Scan(&otpID, &otpBody); err == nil {
		b.OneTimePrekeyID = &otpID
		b.OneTimePrekeyBody = &otpBody
	}
}

// FetchBundles returns a prekey bundle for each of the user's devices, the
// first device first, and uses up one one-time prekey of each. A user with no
// keys has no bundles.
func (r *E2EERepository) FetchBundles(ctx context.Context, targetUID string) ([]models.PrekeyBundle, error) {
	tx, err := config.DB.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)

	rows, err := tx.Query(ctx, `
		SELECT device_id, device_number, identity_key, signed_prekey, signed_prekey_signature
		FROM user_devices WHERE user_id = $1::uuid ORDER BY device_number`, targetUID)
	if err != nil {
		return nil, err
	}
	bundles := []models.PrekeyBundle{}
	for rows.Next() {
		b := models.PrekeyBundle{UserID: targetUID}
		if err := rows.Scan(&b.DeviceID, &b.DeviceNumber, &b.IdentityKey, &b.SignedPrekey, &b.Signature); err != nil {
			rows.Close()
			return nil, err
		}
		bundles = append(bundles, b)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}

	for i := range bundles {
		takeOneTimePrekey(ctx, tx, &bundles[i])
	}
	if err := tx.Commit(ctx); err != nil {
		return nil, err
	}
	return bundles, nil
}

func (r *E2EERepository) GetOTPCount(ctx context.Context, uid, deviceID string) (int, error) {
	query := `SELECT COUNT(*) FROM one_time_prekeys WHERE user_id = $1::uuid AND device_id = $2;`
	var count int
	err := config.DB.QueryRow(ctx, query, uid, deviceID).Scan(&count)
	return count, err
}

func (r *E2EERepository) SetVerificationStatus(ctx context.Context, uid, targetUID string, isVerified bool) error {
	query := `
		INSERT INTO user_verifications (user_id, verified_user_id, is_verified, updated_at)
		VALUES ($1::uuid, $2::uuid, $3, NOW())
		ON CONFLICT (user_id, verified_user_id)
		DO UPDATE SET is_verified = $3, updated_at = NOW();
	`
	_, err := config.DB.Exec(ctx, query, uid, targetUID, isVerified)
	return err
}

func (r *E2EERepository) GetVerificationStatus(ctx context.Context, uid, targetUID string) (bool, error) {
	query := `
		SELECT is_verified 
		FROM user_verifications 
		WHERE user_id = $1::uuid AND verified_user_id = $2::uuid;
	`
	var isVerified bool
	err := config.DB.QueryRow(ctx, query, uid, targetUID).Scan(&isVerified)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	return isVerified, nil
}

func (r *E2EERepository) InvalidateUserVerifications(ctx context.Context, uid string) error {
	query := `
		UPDATE user_verifications 
		SET is_verified = FALSE, updated_at = NOW() 
		WHERE verified_user_id = $1::uuid;
	`
	_, err := config.DB.Exec(ctx, query, uid)
	return err
}

// ResetUserKeys wipes the keys of one of the user's devices (its prekeys go
// with it) and the encrypted copies waiting for it. The account's other
// devices keep theirs.
func (r *E2EERepository) ResetUserKeys(ctx context.Context, uid string, device int) error {
	tx, err := config.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	// The device's one-time prekeys are removed with it (ON DELETE CASCADE).
	_, err = tx.Exec(ctx, `DELETE FROM user_devices WHERE user_id = $1::uuid AND device_number = $2;`, uid, device)
	if err != nil {
		return err
	}

	_, err = tx.Exec(ctx, `DELETE FROM message_copies WHERE target_user = $1::uuid AND target_device = $2;`, uid, device)
	if err != nil {
		return err
	}

	_, err = tx.Exec(ctx, `
		UPDATE user_verifications 
		SET is_verified = FALSE, updated_at = NOW() 
		WHERE verified_user_id = $1::uuid;
	`, uid)
	if err != nil {
		return err
	}

	return tx.Commit(ctx)
}

// FeatureGroupE2EE is what a device says when its app can send and read
// end-to-end encrypted group messages.
const FeatureGroupE2EE = "group_e2ee"

var knownFeatures = map[string]bool{FeatureGroupE2EE: true}

// CleanFeatures keeps the features the server knows, once each, so a device
// can't fill the table with junk.
func CleanFeatures(in []string) []string {
	out := []string{}
	seen := map[string]bool{}
	for _, f := range in {
		if knownFeatures[f] && !seen[f] {
			seen[f] = true
			out = append(out, f)
		}
	}
	return out
}

// SetFeatures records what one of uid's devices supports. It reports whether
// the device exists: a device that has never uploaded keys has no row.
func (r *E2EERepository) SetFeatures(ctx context.Context, uid, deviceID string, features []string) (bool, error) {
	tag, err := config.DB.Exec(ctx, `
		UPDATE user_devices SET features = $3::text[], updated_at = NOW()
		WHERE user_id = $1::uuid AND device_id = $2;
	`, uid, deviceID, CleanFeatures(features))
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// SupportsGroupE2EE says, for each of userIDs, whether every one of their
// devices supports group encryption. Someone with no device, or one that
// hasn't said so, doesn't.
func (r *E2EERepository) SupportsGroupE2EE(ctx context.Context, userIDs []string) (map[string]bool, error) {
	out := make(map[string]bool, len(userIDs))
	for _, id := range userIDs {
		out[id] = false
	}
	if len(userIDs) == 0 {
		return out, nil
	}
	rows, err := config.DB.Query(ctx, `
		SELECT user_id::text, bool_and($2 = ANY(features))
		FROM user_devices WHERE user_id = ANY($1::uuid[])
		GROUP BY user_id;
	`, userIDs, FeatureGroupE2EE)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		var ok bool
		if err := rows.Scan(&id, &ok); err != nil {
			return nil, err
		}
		out[id] = ok
	}
	return out, rows.Err()
}
