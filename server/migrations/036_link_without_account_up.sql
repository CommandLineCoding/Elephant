-- A device that asks to be linked has no account until an existing device
-- approves it (docs/MULTI_DEVICE.md), so a pending device has no user yet.
-- Nothing has used pending_devices before this.
ALTER TABLE pending_devices ALTER COLUMN user_id DROP NOT NULL;

-- When the new device collected its tokens. It can only do that once.
ALTER TABLE pending_devices ADD COLUMN IF NOT EXISTS collected_at TIMESTAMPTZ;

-- Without a user there is no "one waiting device per account" to keep. The
-- number of waiting devices is capped by the server instead.
DROP INDEX IF EXISTS idx_pending_devices_one;
CREATE INDEX IF NOT EXISTS idx_pending_devices_expiry ON pending_devices(expires_at);
