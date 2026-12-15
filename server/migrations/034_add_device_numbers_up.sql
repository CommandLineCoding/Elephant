-- Groundwork for using one account on several devices (docs/MULTI_DEVICE.md).
-- Nothing reads these yet, and every existing account keeps working as it did.

-- Each device of an account has a number the Signal address is built from.
-- The one device every account has today is device 1.
ALTER TABLE user_devices ADD COLUMN IF NOT EXISTS device_number SMALLINT NOT NULL DEFAULT 1;
ALTER TABLE user_devices ADD COLUMN IF NOT EXISTS name TEXT NOT NULL DEFAULT '';
ALTER TABLE user_devices ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT NOW();
CREATE UNIQUE INDEX IF NOT EXISTS idx_user_devices_number ON user_devices(user_id, device_number);

-- The next number to hand out. It only goes up, so the number of a device that
-- was removed is never given to another one (an old session could still be
-- addressed to it).
ALTER TABLE users ADD COLUMN IF NOT EXISTS next_device_number SMALLINT NOT NULL DEFAULT 2;

-- A device that asked to be linked and is waiting for an existing device to
-- approve it. It holds the new device's public keys until then.
CREATE TABLE IF NOT EXISTS pending_devices (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    identity_key TEXT NOT NULL,
    signed_prekey TEXT NOT NULL,
    signed_prekey_signature TEXT NOT NULL,
    one_time_prekeys JSONB NOT NULL DEFAULT '[]',
    features TEXT[] NOT NULL DEFAULT '{}',
    secret_hash TEXT NOT NULL,
    device_number SMALLINT,
    approved_at TIMESTAMPTZ,
    expires_at TIMESTAMPTZ NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- An account has at most one device waiting for approval.
CREATE UNIQUE INDEX IF NOT EXISTS idx_pending_devices_one ON pending_devices(user_id) WHERE approved_at IS NULL;

-- The copy of a message meant for one device, when it is not the copy kept in
-- messages.content (which is for the recipient's first device). It also holds
-- the sync copies for the sender's own other devices. It goes with the message.
CREATE TABLE IF NOT EXISTS message_copies (
    message_id UUID NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    target_user UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    target_device SMALLINT NOT NULL,
    content TEXT NOT NULL,
    PRIMARY KEY (message_id, target_user, target_device)
);

CREATE INDEX IF NOT EXISTS idx_message_copies_device ON message_copies(target_user, target_device);
