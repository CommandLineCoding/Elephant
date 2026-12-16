-- Which device of the sender sent a message. A device can only read a message
-- it sent, or one with a copy for it, so a device linked later doesn't see what
-- came before (docs/MULTI_DEVICE.md). Every message so far is from device 1.
ALTER TABLE messages ADD COLUMN IF NOT EXISTS sender_device SMALLINT NOT NULL DEFAULT 1;
