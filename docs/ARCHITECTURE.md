# Elephant — architecture

Real-time messaging built on Go, Flutter and PostgreSQL 16. This document describes the
runtime shape of the system and traces a single session end to end, from login through to a
persisted message.

Transport between client and server is TLS-protected. Direct messages are end-to-end
encrypted with the Signal Protocol, and group messages with Signal sender keys once every
member's app supports it (see [GROUP_E2EE.md](GROUP_E2EE.md)). The server relays ciphertext
and keeps only who sent it to whom, when, and how large it is. To make the size say less,
the app pads what it encrypts with trailing spaces to 256, 512, 1024 or 2048 bytes, so most
messages, reactions and short replies look the same size (`mobile/lib/core/message_padding.dart`).

---

## 1. The three tiers

**Mobile client — Flutter / Dart**

Three concerns, kept separate. The `http` package handles the request/response surface:
registration, login, OAuth callbacks and user discovery. `web_socket_channel` owns the single
long-lived connection that carries live messages. `sqflite` and `provider` hold local state, so
the UI has something to render before the socket reconnects.

**Go server — containerised**

`chi` handles routing and the middleware chain. A `gorilla/websocket` hub owns the set of
active connections. Underneath sit the service layer (auth, users, chat) and a repository layer
that talks to PostgreSQL through a `pgx` pool. The directory layout follows that split:
`routes/`, `middlewares/`, `controllers/`, `services/`, `repository/`, `models/`.

**PostgreSQL 16**

Reached only through the repository layer. The schema serves two opposing access patterns: a
write-heavy dispatch path on the hot side, and a read-heavy history path on reconnect.
Migrations live in `server/migrations/`, are embedded in the binary, and are applied when the server starts.

---

## 2. Session flow, step by step

### Step 1 — the login request leaves the client

The client either posts credentials, or redirects into Google or GitHub OAuth and returns
through the configured callback URL.

One detail worth knowing before you debug a failed login: usernames are normalised to lowercase
and given a random four-digit discriminator at registration. Registering as `abc` may store
`abc.4821`. The discriminated name returned by the registration response is the one to log in
with.

### Step 2 — middleware runs before any handler

CORS, rate limiting, logging and, on protected routes, JWT verification. Rate limiting in front
of the auth endpoints matters more than it looks: an Argon2id verification is deliberately
expensive, so an unthrottled login endpoint is an easy way to burn server memory and CPU.

### Step 3 — credentials are verified and a token is issued

Argon2id compares the submitted password against the stored hash. The cost parameters are
configurable — memory, iterations and parallelism — and they are a real tradeoff rather than a
default to copy: raising them strengthens the hash and lengthens every login.

On success the auth service signs a JWT with the configured secret and returns it.

### Step 4 — the client stores the token and discovers users

Subsequent REST calls carry the JWT. Discovery results and message history land in the local
`sqflite` store so the app has state to render offline and on cold start.

### Step 5 — the connection upgrades to a WebSocket

The client opens a WSS connection. The hub authenticates the JWT, registers the connection
against the user, and spawns a goroutine to service it.

This is the design decision that shapes everything else. One goroutine per connection sounds
extravagant, but a goroutine starts at a few kilobytes of stack and the Go scheduler parks
blocked ones for free. Thousands of idle clients cost very little. The equivalent thread-per-
connection model would not survive the same load.

### Step 6 — a message fans out through channels

An inbound message reaches the hub, which looks up the recipient's registered connection and
writes to that connection's send channel. Each connection's writer goroutine drains its own
channel, so a slow client cannot block the hub or any other client.

### Step 7 — the message is persisted, then replayed later

The repository layer writes through the `pgx` pool. On reconnect, the client pulls history back
over REST and reconciles it against the local store.

---

## 3. Infrastructure

Fully containerised with Docker and Podman. `compose.yaml` pulls the published image;
`compose.dev.yaml` overrides it to build from `server/Dockerfile` so local changes take effect
immediately. GitHub Actions builds and publishes images to GHCR and Docker Hub, and attaches
Android APKs to GitHub Releases, on every version tag push.

Health check: `GET /api/health` reports Postgres reachability and a timestamp.

---

## 4. Mermaid sources

These render natively on GitHub, so they can live directly in `README.md`.

### Layered architecture

```mermaid
flowchart TB
  subgraph client["Mobile client — Flutter / Dart"]
    rest["REST client<br/><small>http · login, discovery</small>"]
    ws["Socket channel<br/><small>web_socket_channel</small>"]
    local["Local store<br/><small>sqflite · provider</small>"]
  end

  subgraph server["Go server — Docker / Podman"]
    router["Router + middleware<br/><small>chi · CORS, rate limit, JWT</small>"]
    hub["WebSocket hub<br/><small>gorilla/websocket</small>"]
    auth["Auth service<br/><small>argon2 · golang-jwt · OAuth</small>"]
    chat["Chat services<br/><small>discovery, dispatch</small>"]
    repo["Repository<br/><small>pgx pooled queries</small>"]
  end

  db[("PostgreSQL 16<br/><small>users, messages, migrations</small>")]

  rest -- "HTTPS" --> router
  ws -- "WSS" --> hub
  router --> auth
  router --> chat
  hub --> chat
  auth --> repo
  chat --> repo
  repo --> db
```

### Session flow

```mermaid
sequenceDiagram
  participant C as Flutter client
  participant M as chi + middleware
  participant A as Auth service
  participant H as WebSocket hub
  participant D as PostgreSQL

  C->>M: POST /api/auth/login
  M->>M: CORS, rate limit, logging
  M->>A: verify credentials
  A->>D: fetch stored hash
  A->>A: Argon2id compare
  A-->>C: signed JWT
  C->>H: WSS upgrade (JWT)
  H->>H: register connection, spawn goroutine
  C->>H: send message
  H-->>C: fan out to recipient channel
  H->>D: persist via pgx pool
  C->>D: replay history on reconnect
```

## 5. Devices

An account can have up to five devices (off until the server's `MULTI_DEVICE` setting is on). Each has its own Signal identity, and the Signal address is `(userId, deviceNumber)`. The hub keeps one connection per device, not per user, and presence stays per user: a person is online if any device is.

A direct message is sent as one ciphertext for each device of the recipient plus a sync copy for each of the sender's other devices (`copies` on the chat frame). The server keeps one row in `messages` (the copy for the receiver's lowest device) and the rest in `message_copies`, and each device reads its own copy in the history. A call offer is sealed the same way, and once a device answers, the call is between that device and the caller's. A new device is added by approval from one already signed in, never by password. The whole design, with what was built and its limits, is in [`MULTI_DEVICE.md`](MULTI_DEVICE.md).

## 6. Chat backup (on the phone)

Messages live only on the phone, and the server can't read them, so a backup is made by the app and never touches the server.

**Settings → Chat backup → Back up now** writes one file (`elephant-backup-YYYY-MM-DD.elbk`) wherever the person picks with Android's file picker. **Restore from a backup** reads one back.

- **What is in it:** messages, chats, call history, pins/archive/mute, starred messages, chat folders, broadcast lists and nicknames, as rows of the local tables. Messages that were never sent are left out.
- **What is not:** the Signal keys, sessions and identity, the queue of unsent messages, drafts, wallpapers and other settings, and anything the server can say again (such as group members).
- **Passphrase:** 30 random digits made by the app (about 100 bits), shown once in six groups of five. It is the only way in: it can't be recovered. Spaces and dashes are ignored when it is typed.
- **Format:** `"ELEPHBK"`, a version byte (1), scrypt's `log2(N)`, `r` and `p` (one byte each; the app writes 15, 8 and 1), a 16-byte salt and a 12-byte nonce, then the gzipped JSON snapshot encrypted with AES-256-GCM and its 16-byte tag. The 32-byte key is `scrypt(passphrase, salt)`. The header is the GCM associated data, so changing the cost or salt makes the file unreadable instead of weaker. A reader refuses a version it doesn't know and cost settings that would take unreasonable memory.
- **Restoring** replaces the chat tables in one transaction, so a wrong passphrase, a damaged file or another account's backup changes nothing. The backup records the account it was made for and only restores onto that account.

**Why the Signal keys are not included.** A Signal session is a ratchet: if two phones used the same copy of it, each would break the other's messages. Restoring only the identity key would keep safety numbers, but then sessions would still have to be started again. Rather than carry a half-working copy, a restored phone signs in and makes new keys like any new device. Contacts see a changed safety number (and may be asked to verify again), and messages sent to the old phone before then can't be read. Old messages are fine: they are stored decrypted on the phone and are what the backup holds.
