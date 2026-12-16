-- Which device of the receiver messages.content is encrypted for. The other
-- devices' copies are in message_copies. Every message so far was for the
-- receiver's one device, 1 (docs/MULTI_DEVICE.md).
ALTER TABLE messages ADD COLUMN IF NOT EXISTS content_device SMALLINT NOT NULL DEFAULT 1;
