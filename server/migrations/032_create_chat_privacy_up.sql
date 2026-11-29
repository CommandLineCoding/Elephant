-- Per-person privacy: what one person lets another see of them, overriding
-- their global settings for that one person. A NULL column means "use the
-- global setting". A row with every column NULL is deleted instead.
CREATE TABLE IF NOT EXISTS chat_privacy (
    owner_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    peer_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    online_status TEXT CHECK (online_status IN ('everyone', 'contacts', 'nobody')),
    read_receipts BOOLEAN,
    typing BOOLEAN,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (owner_id, peer_id),
    CHECK (online_status IS NOT NULL OR read_receipts IS NOT NULL OR typing IS NOT NULL)
);
