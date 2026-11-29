-- What each of a person's devices supports, such as 'group_e2ee'. The app says
-- so when it uploads its keys. Empty for devices that haven't said.
ALTER TABLE user_devices ADD COLUMN IF NOT EXISTS features TEXT[] NOT NULL DEFAULT '{}';
