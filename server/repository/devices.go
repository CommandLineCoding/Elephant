package repository

import (
	"context"
	"errors"
	"time"

	"github.com/commandlinecoding/elephant/server/config"
)

// Device is one of the devices an account can read its messages on.
type Device struct {
	Number   int       `json:"device_number"`
	Name     string    `json:"name"`
	AddedAt  time.Time `json:"added_at"`
	Features []string  `json:"features"`
	// Current is true for the device that is asking.
	Current bool `json:"current"`
}

var (
	// ErrNoSuchDevice means the account has no device with that number.
	ErrNoSuchDevice = errors.New("no such device")
	// ErrLastDevice means the device is the only one the account has.
	ErrLastDevice = errors.New("the last device can't be removed")
)

// ListDevices returns the account's devices, the first one first.
func (r *E2EERepository) ListDevices(ctx context.Context, uid string, current int) ([]Device, error) {
	rows, err := config.DB.Query(ctx, `
		SELECT device_number, name, created_at, features
		FROM user_devices WHERE user_id = $1::uuid ORDER BY device_number`, uid)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	devices := []Device{}
	for rows.Next() {
		var d Device
		if err := rows.Scan(&d.Number, &d.Name, &d.AddedAt, &d.Features); err != nil {
			return nil, err
		}
		if d.Features == nil {
			d.Features = []string{}
		}
		d.Current = d.Number == current
		devices = append(devices, d)
	}
	return devices, rows.Err()
}

// RemoveDevice takes one device off the account: its keys, the copies of
// messages waiting for it and its signed-in sessions are deleted. The number is
// not handed out again. The last device can't be removed.
func (r *E2EERepository) RemoveDevice(ctx context.Context, uid string, number int) error {
	tx, err := config.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	// Lock the account's device rows so two removals can't each see "another
	// device is left" and take the last two away.
	rows, err := tx.Query(ctx, `SELECT device_number FROM user_devices WHERE user_id = $1::uuid FOR UPDATE`, uid)
	if err != nil {
		return err
	}
	total, found := 0, false
	for rows.Next() {
		var n int
		if err := rows.Scan(&n); err != nil {
			rows.Close()
			return err
		}
		total++
		found = found || n == number
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	if !found {
		return ErrNoSuchDevice
	}
	if total <= 1 {
		return ErrLastDevice
	}

	// The device's one-time prekeys are removed with it (ON DELETE CASCADE).
	for _, q := range []string{
		`DELETE FROM user_devices WHERE user_id = $1::uuid AND device_number = $2`,
		`DELETE FROM message_copies WHERE target_user = $1::uuid AND target_device = $2`,
		`DELETE FROM refresh_tokens WHERE user_id = $1::uuid AND device_number = $2`,
	} {
		if _, err := tx.Exec(ctx, q, uid, number); err != nil {
			return err
		}
	}
	return tx.Commit(ctx)
}
