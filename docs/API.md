# Relay hub API (v1)

The hub is the only thing that talks to Google Messages. Every Mac app is a
client of the hub. This file is the contract between `hub/` and `mac/`.

- Transport: HTTPS (`relay-hub serve --tls-listen`, e.g. `https://<hub-host>`)
  with the hub's self-signed certificate. Clients pin it by the SHA-256 of
  its DER bytes (`relay-hub fingerprint`) and refuse anything else.
- Auth: every request, including the event stream and media, carries
  `Authorization: Bearer <token>`. Wrong or missing token: `401`. After
  repeated bad tokens from one IP on the public listener, more bad ones get
  `429` for 15 minutes. The right token always works.
- The public listener takes at most 64 connections per IP.
- Plain HTTP (`--listen`) is off by default and accepts loopback only (`403`
  otherwise). For local development and the hub's updater.
- Bodies are JSON, keys are `snake_case`. Errors are non-2xx with
  `{"error": "human readable message"}`. Clients must show that message; they
  must never swallow it.
- Timestamps (`ts`, `last_ts`) are Unix **microseconds** (int64).

## Sync model

Every conversation row and message row carries a `seq`. Any change to a row
(new message, status change, reaction, unread flip, deletion) gives it a new,
higher `seq`. A client stores the highest `next` it has applied and asks for
everything after it. Deletions are rows with `"deleted": true`, never missing
rows. Clients upsert by `id`.

Pending outgoing messages appear immediately as a row with id `tmp:<uuid>`.
When the phone echoes the real message, the hub marks the `tmp:` row
`deleted: true` and inserts the real message (which carries the same `tmp_id`).

## Endpoints

### `GET /v1/status`

```json
{
  "state": "unpaired | pairing | connecting | connected | error",
  "error": "",
  "qr_url": "",
  "pair_emoji": "",
  "phone_responding": true,
  "browser_active": true,
  "browser_inactive_reason": "",
  "phone_battery_low": false,
  "backfill": {
    "running": false,
    "conversations_total": 0,
    "conversations_done": 0,
    "messages": 0,
    "paused": "",
    "error": ""
  },
  "seq": 0,
  "version": "23e24e8438f9"
}
```

- `version`: hub build (git tree hash of `hub/`).
- `state`
  - `unpaired`: no phone paired. Client offers "Pair phone" -> `POST /v1/pair/start`.
  - `pairing`: either `pair_emoji` is set (Google-account pairing: show it
    large; the user taps the same emoji on the phone), or `qr_url` holds the
    string to render as a QR code (changes roughly every 30 s).
  - `connecting`: paired, connecting to Google.
  - `connected`: live.
  - `error`: `error` says what is wrong. Pairing may be required again.
- `browser_active: false` means Google Messages was opened in another browser
  and took the session. `browser_inactive_reason` is the human text. Client
  offers "Use Relay here" -> `POST /v1/reclaim`.
- `phone_responding: false` means Google can't reach the phone.
- `backfill` loads older history slowly (one request per 20 s) while `running`.
  `paused` says why it is waiting (phone not responding, battery low, another
  browser active, Google asked to slow down); it is not an error. `error` is a
  real failure (the hub retries after 5 min); show it.

### `GET /v1/sync?since=<seq>&limit=<n>`

`limit` defaults to 500, max 2000. Returns rows with `seq > since`, in seq
order, up to `limit` rows total across both arrays.

```json
{
  "conversations": [Conversation],
  "messages": [Message],
  "next": 1234,
  "more": true
}
```

Keep calling with `since = next` until `more` is false.

#### Conversation

```json
{
  "id": "123",
  "seq": 10,
  "name": "Mom",
  "is_group": false,
  "protocol": "rcs | sms",
  "status": "active | archived | deleted | spam | blocked | other",
  "read_only": false,
  "unread": true,
  "pinned": false,
  "last_ts": 1730000000000000,
  "snippet": "See you soon",
  "snippet_from_me": false,
  "snippet_sender": "Mom",
  "avatar_color": "#ff7043",
  "participants": [
    {
      "id": "5",
      "name": "Mom",
      "first_name": "Mom",
      "number": "+12025550123",
      "formatted_number": "(202) 555-0123",
      "is_me": false,
      "avatar_color": "#ff7043"
    }
  ],
  "deleted": false
}
```

Show conversations with `status` `active` (and `archived` in an Archive view).
Hide `deleted: true` and status `deleted`.

#### Message

```json
{
  "id": "abc | tmp:<uuid>",
  "seq": 11,
  "conversation_id": "123",
  "sender_id": "5",
  "sender_name": "Mom",
  "from_me": false,
  "ts": 1730000000000000,
  "status": "sending | sent | delivered | read | failed | received | info | pending_download | download_failed",
  "status_text": "",  // why it failed, or for pending_download / download_failed a full sentence to show as is
  "protocol": "sms | mms | rcs",
  "text": "body",
  "subject": "",
  "attachments": [
    {
      "index": 0,
      "kind": "image | video | audio | file",
      "mime": "image/jpeg",
      "name": "IMG_0001.jpg",
      "size": 123456,
      "width": 1080,
      "height": 1920,
      "has_thumbnail": true
    }
  ],
  "reactions": [
    {"emoji": "❤️", "participant_ids": ["5"], "from_me": false}
  ],
  "reply_to_id": "",
  "tmp_id": "",
  "deleted": false
}
```

`pending_download`: the phone received a placeholder (MMS, some RCS media) and
hadn't finished downloading it when the hub stored it. The finished message
replaces it under the same id. The hub re-checks conversations with pending
downloads from the last 3 days (newest 25 messages; per conversation after
15 min, then backing off to 30 min, 1 h … 12 h, about a dozen checks in all; at
most 5 conversations per 5 min, through the history pacer), so a missed
"downloaded" update still arrives. Clients may treat older pending
downloads as never downloaded.

- `status: info` rows are system lines ("Mom left the group"); render them
  centred and grey, not as bubbles. `text` holds the human text.
- `status: failed`: render the bubble with a red "Not delivered" and
  `status_text`.
- Bubble colour: `from_me` and `protocol: rcs` -> blue; `from_me` and
  `sms`/`mms` -> green; incoming -> grey.

### `GET /v1/media/{message_id}/{index}` and `?thumb=1`

Returns the decrypted attachment bytes with the right `Content-Type`.
`?thumb=1` returns the thumbnail (404 if `has_thumbnail` is false). Responses
are immutable: clients cache them forever by URL. `404` when there is no file
to give: the phone hasn't downloaded it, or Google has only a preview. That can
change, so clients ask again when the user opens the attachment.

### `GET /v1/avatar/{participant_id}`

Contact photo bytes, or `404` when the contact has no photo.

### `POST /v1/send`

```json
{"conversation_id": "123", "text": "hi", "reply_to_id": ""}
```

-> `200 {"tmp_id": "<uuid>", "message_id": "tmp:<uuid>"}` as soon as the
pending row is written. Fails with `409` straight away when the hub is not
connected. Anything that goes wrong after that (upload failed, phone rejected
it) turns the pending row into `status: failed` with `status_text`.

### `POST /v1/send-media` (multipart/form-data)

Fields: `conversation_id`, optional `text` (caption), `file`. Same response as
`/v1/send`. Max 100 MB (Google will reject most MMS over ~1 MB on SMS chats;
that error comes back as a failed message).

### `POST /v1/read`

`{"conversation_id": "123", "message_id": "abc"}` -> `{"ok": true}`

### `POST /v1/react`

`{"message_id": "abc", "emoji": "❤️", "action": "add | remove | switch"}` -> `{"ok": true}`

### `POST /v1/typing`

`{"conversation_id": "123"}` -> `{"ok": true}`. Send at most every 5 s while
the user types.

### `POST /v1/conversations`

`{"numbers": ["+12025550123"], "name": "Ski trip"}` -> `{"conversation_id": "123"}`.
Gets or creates the chat with those numbers (more than one = group). `name` is
optional and only used when the phone creates a new RCS group.

### `GET /v1/contacts`

`{"contacts": [{"id": "5", "contact_id": "k5", "name": "Avery", "number": "+12025550123",
"formatted_number": "(202) 555-0123", "avatar_color": "#ef6c00"}], "fetched_at": 1731200000000, "error": ""}`.
The phone's address book, cached on the hub: the hub asks the phone at most
once a day (when a client asks and the cache is older than 24 h). If that
refresh fails, `contacts` is the older list and `error` says why. `409` if
there is no cached list and Google isn't connected. Clients merge this with
the participants of existing conversations for recipient search.

### `POST /v1/conversations/{id}/action`

`{"action": "archive"}` -> `{"ok": true}`. Actions:

- Sent to the phone: `archive`, `unarchive`, `delete`, `block` (1:1 only).
  The hub updates the stored conversation as soon as the phone accepts.
  `409` if Google isn't connected, `502` if the phone refuses.
- Relay-only, kept on the hub and shared by every Mac (Google's protocol
  can't set these on the phone): `mark_unread`, `pin`, `unpin`, `mute`,
  `unmute`.

Conversation rows carry the result: `unread` and `pinned` are the effective
values; `phone_unread`/`phone_pinned` are what the phone reports;
`marked_unread` and `muted` are Relay's. `POST /v1/read` clears
`marked_unread` and only goes to the phone if it still has the chat unread.

### `POST /v1/messages/{id}/delete` and `/retry`

`delete` deletes a message on the phone (a pending/failed send is just
removed). `retry` resends a failed `tmp:` message with the same tmp id, so the
phone can recognise a duplicate; `409` for anything else.

Pending sends never stay `sending` forever: if Google reported the phone not
responding, the row fails 2 min after the phone is reachable again; any send
with no echo fails after 10 min. The `status_text` says which.

### `POST /v1/pair/google`

`{"cookies": {"SID": "…", "HSID": "…", "SSID": "…", "APISID": "…", "SAPISID": "…", "OSID": "…", …}}`
-> `200 {"emoji": "🦊"}`. Google-account pairing (Google removed QR pairing
from current phones). The app gets the cookies from Google's own sign-in page
in a private, throwaway web view (OSID from messages.google.com, the rest from
.google.com) and the hub keeps them to stay paired. `400` if a required cookie
is missing; `502` with Google's reason if the sign-in or phone refused. After
the user taps the emoji, status moves to `connecting` then `connected`;
failures (wrong emoji, cancelled on phone, timeout) land in `status.error`.

### `POST /v1/pair/start`, `POST /v1/pair/cancel`

Start QR pairing (older phones), or cancel either kind of pairing. Progress
arrives as `status` events.

### `POST /v1/unpair`

Unpairs from the phone. Message history stays on the hub.

### `POST /v1/reclaim`

Takes the Google Messages session back after another browser took it.

### `POST /v1/resync`

Re-lists conversations and fills any gaps.

### `GET /v1/events` (Server-Sent Events)

`Content-Type: text/event-stream`. Events:

```
event: hello
data: {"seq": 123, "status": {...status...}}

event: status
data: {...status...}

event: seq
data: {"seq": 124}

event: typing
data: {"conversation_id": "123", "participant_id": "5", "typing": true}

: ping
```

- On `hello` and on every `seq` event, the client runs the sync loop.
- A `: ping` comment arrives every 20 s. If nothing arrives for 45 s the
  client drops the connection and reconnects (backoff 1 s, 2 s, 4 s … max 30 s)
  and shows "Can't reach hub" until it reconnects.

### `POST /v1/incidents`

`{"kind": "Sync keeps failing", "detail": "...", "version": "<app build>"}` -> `{"ok": true}`

An app reports a bug, crash or lasting error. `kind` is fixed text, specifics
go in `detail`. The hub redacts it, groups repeats, and starts the fixer when
one is configured. Detail lines starting with `system: ` (what a frozen app was
waiting for) are kept but don't count for grouping.
Answers 400 if `kind` is empty or `version` isn't a build number (1 to 20
characters, `0-9` and `a-z`).

### `GET /v1/incidents`

Recorded incidents, newest first.
