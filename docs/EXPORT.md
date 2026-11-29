# Exporting your data

**Settings → Chat backup → Export my data** makes three files and opens the system share sheet, so they can go to a file manager, a cloud app or an email:

| File | What it is |
|---|---|
| `elephant-chats-<date>.html` | The chats on this phone as a page any browser opens. Nothing is loaded from elsewhere. |
| `elephant-chats-<date>.json` | The same chats for programs. |
| `elephant-account-<date>.json` | What the server keeps about the account, as [`GET /api/users/me/export`](API_CONTRACTS.md#13-export-your-data) returns it. If the server can't be reached, the chats are still exported and the app says so. |

None of them is encrypted: anyone who gets them can read them, so the app asks before making them. They can't be restored either; that is what the [encrypted backup](../mobile/lib/services/backup.dart) is for.

The chats come from the phone, not the server. Direct messages are end to end encrypted, so the server only has ciphertext that it can't turn back into text.

## The chats JSON file

```json
{
  "app": "elephant",
  "format": 1,
  "user_id": "<UUID>",
  "exported_at": "2026-11-25T18:00:00.000Z",
  "chats": [
    {
      "id": "<UUID of the other person, or of the group>",
      "title": "Maya",
      "username": "maya.0042",
      "is_group": false,
      "messages": [
        {
          "id": "<UUID>",
          "sender_id": "<UUID>",
          "sender_name": "You",
          "text": "See you at 6",
          "kind": null,
          "data": null,
          "created_at": "2026-11-20T09:01:00.000Z",
          "edited_at": null,
          "deleted_at": null,
          "delivered_at": "2026-11-20T09:01:02.000Z",
          "expires_at": null,
          "is_read": true,
          "reply_to_id": null,
          "sent": true
        }
      ],
      "calls": [
        {
          "id": "<UUID>",
          "outgoing": true,
          "outcome": "answered",
          "started_at": "2026-11-20T09:07:00.000Z",
          "duration_seconds": 75
        }
      ]
    }
  ]
}
```

- `chats` are ordered by their latest message or call, newest first, as in the chat list. Messages are oldest first.
- `title` and `sender_name` are what this phone shows: a nickname you gave the person, else their name. Your own messages are `"You"`.
- `text` is the message as typed, with mentions as plain `@Name`. A message this phone could not decrypt starts with `🔒`. A message deleted for everyone has an empty `text` and a `deleted_at`.
- `kind` and `data` are the [structured payload](API_CONTRACTS.md#structured-messages) when the message has one, for example a shared location, a poll or a `timer`. Actions (`reaction`, `vote`, `pin`) change another message rather than being one: they are in the JSON but not on the page, and not counted as messages.
- `sent` is false for a message still waiting to go out.
- Times are UTC, in ISO 8601.

`format` goes up if a field changes meaning. New fields can appear without it.

## The page

One section per chat, with a list of chats at the top. Each message shows who sent it, the text and when (in the phone's time zone), and `edited` if it was edited. Calls appear in the chat where they happened. Locations and shared contacts show a short label, as in the chat list; the JSON file has the details.

## The account file

[`GET /api/users/me/export`](API_CONTRACTS.md#13-export-your-data) returns it. Like the chats, it is not encrypted and can't be restored.

Secrets are left out (the password hash, token hashes, the two step secret and recovery codes, push endpoint URLs and group invite codes), since each would let whoever holds the file sign in as the person, push to their phone or join their groups. So is data about other people, such as who blocked the person or who reported them. The [API contract](API_CONTRACTS.md#13-export-your-data) lists every section and everything left out.

Direct messages and statuses are end to end encrypted, so in this file they are the ciphertext the phones uploaded, which the server can't turn back into text. Not even the sender can read a direct message they sent, since it is encrypted for the recipient. So the file has only the group messages the person sent. Those sent before groups were end to end encrypted are readable; newer ones are ciphertext too (see [GROUP_E2EE.md](GROUP_E2EE.md)), and the readable copy is in the chats export. Asking with `include=direct_messages` adds the direct message ciphertext.

## Messages come in pages

An account can have any number of messages, so the file has the first page of them (1000 unless `limit` asks for up to 2000). When there are more, `messages_truncated` is `true` and `messages_next` is a cursor: [`GET /api/users/me/export/messages`](API_CONTRACTS.md#more-pages-of-messages) with `after` set to it gives the next page and its own `messages_next`, until it is `null`. Each request reads at most one page, so a big account can't take up the server's memory.

- Every list is `[]` when there is nothing in it, and fields that may be empty in the database are `null`.
- Times are RFC 3339.

`format` goes up if a field changes meaning. New fields can appear without it.
