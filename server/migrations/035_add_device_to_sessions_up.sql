-- Which of the account's devices (user_devices.device_number) a signed-in
-- session belongs to. Every session so far is the account's one device, 1.
ALTER TABLE refresh_tokens ADD COLUMN IF NOT EXISTS device_number SMALLINT NOT NULL DEFAULT 1;
