# Running a server as a Tor onion service

An onion service lets people reach your Elephant server through Tor without your server's address being published. Clients connect to a `.onion` address, and Tor encrypts the connection end to end, so the server doesn't need its own certificate for that path.

**Status:** this is a guide, not a tested deployment. The steps are Tor's standard onion-service setup, but the Elephant side has not been run end to end yet. Please report what you find in an issue.

**Important, read first:** the Android app cannot connect to a `.onion` address yet. Tor support in the app is [#408](https://github.com/CommandLineCoding/Elephant/issues/408). Until it lands, the onion address can be opened by Tor Browser (to check the server is up), but the app has to reach the server another way.

## What works and what doesn't

| | Over the onion service |
|---|---|
| Sign-in, chats, groups, status, backups | Works once the app can use Tor (#408) |
| Push pings (new-message alerts) | The server sends them itself, so they don't go through Tor. Works as before |
| Voice calls | Don't go through Tor. Calls need a direct or TURN path, so they don't work over the onion address |

## Setup (on the same machine as the server)

The server already listens on a local port (`PORT` in `.env`, `3333` by default). Tor forwards the onion address to that port on the same machine.

1. Install Tor from your distribution (for example `apt install tor` or `dnf install tor`).

2. Add this to `/etc/tor/torrc`:

   ```
   HiddenServiceDir /var/lib/tor/elephant/
   HiddenServicePort 80 127.0.0.1:3333
   ```

   `127.0.0.1:3333` must match the server's `PORT` setting. Keep it on `127.0.0.1` so the server is never reachable on the internet by that route.

3. Restart Tor: `sudo systemctl restart tor`.

4. Read your address: `sudo cat /var/lib/tor/elephant/hostname`. It ends in `.onion`.

5. Check it: `curl --socks5-hostname 127.0.0.1:9050 http://<your-address>.onion/api/health` should return a JSON reply with `"success":true`.

Keep the directory `/var/lib/tor/elephant/` private. Its key is the server's identity on Tor. If it's lost, the address changes.

## Server settings

- `TRUSTED_PROXY_HOPS=0`: set this. Tor connects to the server from `127.0.0.1`, which the server treats as a trusted proxy under the default `auto`. Tor passes through any `X-Forwarded-For` header a client sends, so under `auto` a client could claim another address (for example to get around rate limits). `0` ignores forwarded headers entirely.
- Rate limits are per client address. Over Tor, many users share the same few exit addresses, so limits apply to them together. Raise the limits in the code if this becomes a problem for you.
- `PUSH_ALLOW_PRIVATE_ENDPOINTS` is unrelated to Tor and should stay `false`.

## Privacy notes

- The onion address hides where the server runs. It does not hide that someone is running an Elephant server, or what the server stores. The data is still exactly what the server keeps (see [the export](EXPORT.md)).
- Tor hides who connects from the server's side. Anyone who can watch your server's traffic still sees that it talks to Tor.
- Use a strong `JWT_SECRET` and keep the server's operating system up to date, as for any server.
