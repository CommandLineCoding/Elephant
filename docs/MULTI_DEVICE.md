# One account on several devices

Status: **built in 1.0.0** (off until the server's `MULTI_DEVICE` setting is on), from the design agreed in #384. Part of the multi-device epic, #194; the server work is #195 and the app work #196. Where the build differs from the first design, this text says how it works now. The [known limits](#known-limits-in-100) are at the end.

Today an account has one device. Its keys live on the phone, the server keeps one live connection per user, and a message you send from another phone shows up as "Sent from another device" because only the sending phone can read it. This note says how an account gets up to five devices, each with its own keys, that all receive every message.

## How it works, in short

Every device has its **own Signal identity**, its own prekeys and its own sessions. Nothing secret is copied from one device to another. To send a message, the app encrypts it **once for each device** of the recipient and once for each of your **other** devices. The server stores and delivers each copy to the device it is for and still can't read any of them.

A new device is added by a person, from a device that is already signed in. The password is not involved, so knowing it is not enough.

## Decisions

These were agreed for this note.

| Question | Decision |
|---|---|
| How is a device linked? | The new device shows a QR code and an existing device scans it and approves. |
| What does a new device see of old messages? | Nothing from before the link. Chats can be moved with the encrypted chat backup. |
| How are other people told? | A notice in the chat, and the new device starts as unverified. |
| How many devices, and who may add one? | Up to five. Any signed-in device can approve a new one or remove one. |

## Device identity

Each device has a number, 1 to 255, that the server hands out when the device is registered. The Signal address becomes `(userId, deviceNumber)`. Today the app uses `(userId, 1)` for everything, and the server calls the one device `main`, so **an existing account's current device is device 1** and nothing about it changes. Its keys, sessions and chats stay as they are.

The server's `user_devices` table already has one row per `(user_id, device_id)`. It gets a `device_number` column (additive, 1 for every existing row) and a `name` and `created_at` so the list can show "Pixel 7, added 3 days ago". One-time prekeys already hang off `(user_id, device_id)`, so each device keeps its own.

## Linking a device

The new phone **needs no sign-in**. Approving it from a device that is already signed in is the only gate, like Signal's. That also works for accounts that sign in with Google or GitHub, which have no password.

1. On the new phone, choose **Link to an existing account**. It makes its identity keys and prekeys and asks the server to link it (`POST /api/devices/link`). The server keeps the request for **5 minutes** and answers with a request ID and a **secret** that only this phone ever sees.
2. The phone shows a **QR code** with the request ID and a short code made from its identity key. **The secret is never in the QR code**, so anyone who photographs it still can't collect the login.
3. On a signed-in phone, **Settings → Linked devices → Link a device** scans the code, loads the request (`GET /api/devices/link/{id}`) and shows the new device's name and the same short code. You compare the two codes, and tap **Approve**. With the app lock on, it asks for the fingerprint first.
4. The server turns the request into a device of the account, with the **keys exactly as the new phone sent them** (the ones whose short code you compared). It hands out the next device number, in one step that also keeps the account to 5 devices. Every other device is told (`devices_changed`).
5. The new phone, which has been polling with its secret (`POST /api/devices/link/{id}/poll`), now collects its **login**: tokens for a session that belongs to the new device, and who it was linked to. This happens **once**. The phone shows which account it joined, so someone who approved a request meant for a different account would be noticed.

If you don't approve within 5 minutes the request is deleted. A request that was approved but never collected is taken off the account again after 2 minutes (its number stays used).

**What stops a stranger:** the server keeps requests for a short time and only releases a login to the phone that made the request; the only way to give that phone an account is approval from a device that is already signed in. Asking needs no sign-in, so it is limited per IP address, the number of waiting requests is capped for the whole server, and the request body is small.

**What can still go wrong:** someone could persuade you to scan *their* QR code and approve it. The server can't tell. The app guards against it by only starting from **Link a device**, showing the device name and the short code on a confirm screen, and sending the "added a device" notice to your other devices and, when you next message them, to your contacts. A device can also only change its own keys, so a linked device can't overwrite another's.

## Sending: one copy per device

The app asks the server for the recipient's **device list** with a prekey bundle for each (`GET /api/e2ee/bundles/{userId}`), then sends one `chat` frame with a `copies` list:

- one ciphertext for each of the recipient's devices, and
- a **sync copy** for each of your own other devices. It arrives with `"sync": true` and shows as a message you sent. This replaces "Sent from another device".

**How it is stored.** `messages` keeps one row per message, as before. Its `content` is the copy for the receiver's lowest-numbered device (`content_device` says which), and every other copy, including the sync copies, goes in `message_copies`. So history, receipts, edit, delete, expiry, export and the conversation list still see one message, a sync copy can't show up as a chat with yourself, and sending the same message ID again changes nothing. The server delivers each device only its own copy.

**Who sent it.** Every chat frame, and every message in the history, carries `sender_device`, set by the server. Each device has its own sessions, so a reader needs it to know which session to decrypt with.

**Stale lists.** The server checks the copies against the devices the two accounts have *now*. If they aren't exactly those devices, nothing is stored or delivered and the sender gets an `error` frame, `devices_changed`, with the current lists. It fetches the new bundles, encrypts again and sends the same message ID again. This is the only way the sender finds out, so a new device never silently misses a message.

**Older apps.** A message with no copies still works between two accounts that each have one device. If either has several, it is refused with `update_required`, so a message never reaches only one of the devices.

**Reading it back.** History and the conversation list are answered for the device that asks (the device its session belongs to). A device reads its own copy if there is one, otherwise the message's `content` if that is the copy made for it, and a message it sent itself (`messages.sender_device`). Anything else isn't shown, which is what makes **a device linked later see nothing from before the link**. Unread counts and the last message in the inbox follow the same rule. Deleting a message for everyone deletes its copies too.

**Edits.** An edit is one new ciphertext, so it is refused (`update_required`) in a chat where either account has several devices (see the limits at the end).

A frame with copies may be up to 64 KB (5 devices for the receiver and 4 of your own, about 4 KB each); any other chat frame stays at 4 KB.

## Telling people

When the app learns that a contact has a device it hadn't heard of (it does when a message goes out with an out-of-date list, and the server answers `devices_changed`), the chat shows a line: **"Asha added a device. Check their safety number."** The line is made on your phone and is never sent, so it isn't in the other person's chat. It is kept with the chat's messages. A contact the app has only just met gets no line, because nothing was "added" to them. Removing a device shows nothing, because it doesn't weaken anything.

## Safety numbers

Safety numbers are **per device**, because each device has its own identity key. The safety number screen for a contact lists their devices, each with its own number and QR code. Verifying marks that device verified.

A contact counts as **verified** only when all of their current devices were checked. Marking someone verified covers the devices they have then; one they add later is shown as "added since you last checked", and the contact stops counting as verified until you check it. (There is no separate "partly verified" state.) What was checked is kept on your phone. Someone you verified before devices existed counts as verified for their first device. This keeps today's rule that verification resets when an identity key changes, applied to each device.

## What the server does

- **Registry.** `GET /api/users/me/devices` lists your devices, and `DELETE /api/users/me/devices/{n}` removes one: its keys and sessions are deleted and its login is ended. Removing the device you are using signs you out. A linked device can't remove the last device on the account.
- **Linking.** `POST /api/devices/link` (no sign-in) asks to be linked, `POST /api/devices/link/{id}/poll` (no sign-in, needs the secret) collects the login, and `GET /api/devices/link/{id}` and `POST /api/devices/link/{id}/approve` (a signed-in device that has set up its keys) show and approve a request. The first two are limited per IP address. All four answer `404` unless the server's `MULTI_DEVICE` setting is on.
- **Bundles.** `GET /api/e2ee/bundle/{userId}` returns a list, one bundle per device. The one-time prekey for each device is used once, as today.
- **Hub.** The WebSocket hub keeps connections per device (`user → device → connection`), not per user. Presence and typing are still per user: a user is online if any device is.
- **Cap.** Linking a sixth device is refused. Numbers are not reused, so an account can link 254 devices in all (numbers 2 to 255) over its life; after that it can't link more.
- **Push.** UnifiedPush endpoints are already per device, so each device gets its own wake-up.

## Calls

An incoming call rings **all** of a person's devices, each with its own encrypted offer (`copies` on the `call_offer`). A device that is closed is woken with a push and rings when it connects. The first to answer wins, and the server tells the others `answered_elsewhere` so they stop ringing, and the call isn't logged as missed on them. After the answer the call is between two devices only: the one that placed it and the one that answered, and the caller holds its network candidates until the answer says which device to seal them for. See "Calls with several devices" in `API_CONTRACTS.md`. One-to-one calls only: group calls still use everyone's first device.

## Groups

A device that joins an account needs the **sender keys** of the groups it is in. Sender keys are sent to each member device over its own session, so a new device gets them the first time each member sends to the group after the link. Until it has one, a message from that member shows "Waiting for this message", and the app asks the sender to share the key again, which the group design already supports. Removing a device changes the keys it held: each remaining device notices the removal when it loads the account's device list again, and in every group it has a sender key in it makes a new one and gives it to everyone who remains, the same as removing a member. If that can't be done at once (no connection), the next message in the group does it.

## Older apps

Apps that don't know about multi-device read the first device only. To avoid messages that quietly never arrive:

- **Linking is switched off until the server's `MULTI_DEVICE` setting is on**, so nothing changes at first.
- Once it is on, if someone with an older app messages a person who has more than one device, the server refuses with an error the older app shows as "couldn't send", instead of delivering to one device only. Devices advertise `multi_device` in the `features` list the server already stores.
- Everyone needs the new app for a multi-device account to work properly, and the release notes will say so.

## What the server can still see

It sees how many devices an account has, their names, when they were added and last connected, and which device each ciphertext is for. It can't read messages or the sync copies. A malicious server could add a device to an account without the user's approval, because it makes the device list. Safety numbers per device and the "added a device" notice are what let people catch that. Signed device lists are planned for v1.8.0 (Safety & trust).

## Other things this touches

- **Sessions.** "Signed-in devices" (sessions) and "Linked devices" become one list, so one place shows what can read your messages. A session without keys, such as a browser, doesn't exist yet.
- **Backup.** A restored backup belongs to the device that made it. Restoring on a new phone links it as a new device, it doesn't take over the old one's number.
- **Disappearing messages, reactions, edits, deletes.** They are messages, so they fan out the same way. Reactions and edits refer to a message by its id, so every copy of a message carries the **same message id inside the encrypted payload**.
- **Export.** The data export lists devices already; it gains the names and numbers.

## To settle while building

- **Message table.** Today `messages.id` is the primary key, and one send is one row. A copy per device needs either a row per copy with its own row id and the shared message id in the payload, or a `receiver_device` column with the primary key changed to `(id, receiver_device)`. The first is additive and is what I would build, but check it against how the app de-duplicates on retry.
- **Device numbers after removal.** Reusing a removed device's number could reuse a stale session. The server will not hand out a number again to an account.

## Known limits in 1.0.0

- **Edits.** A message can't be edited in a chat where either account has several devices; the server refuses it (`update_required`). Edits with a copy for each device are not built.
- **Group calls.** They still use everyone's first device. One-to-one calls ring every device.
- **Message requests.** Accepting a request on one device isn't copied to the others.
- **Statuses.** A status is sealed for each person's first device only, and is read as sent from the poster's first device. So a status reaches only a contact's first device, and one posted from a linked device can't be read by others. Statuses with a copy for each device are not built.
- **A device linked later** sees nothing from before the link, by design.

## Plan

1. This note, agreed on #384.
2. Server (#195): device numbers and names, the registry endpoints, the list bundle, linking, the per-device hub, copies per device, `409 devices_changed`, rate limits, the `MULTI_DEVICE` setting.
3. App (#196): device number and address, fan-out and sync copies, Linked devices and the link flow, per-device safety numbers, the "added a device" notice.
4. Calls ringing every device, and groups for new devices. Done.
5. Device test: link, send both ways, calls, groups, remove, a contact adding a device. Done on two emulators; a pass with two real phones before the release.
