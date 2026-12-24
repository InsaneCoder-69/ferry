# Ferry relay

**Status: deployed & tested on Cloudflare's free plan (12-13).** SQLite-backed Durable Objects work on the free plan, and a phone on mobile data linked through it, then moved to the direct path. The free-tier policy (below) is checked offline by `node relay/test/load.mjs`. Who owns the project's Cloudflare account is owner decision D1 (docs/MASTER-PLAN.md).

## What it does

A Mac and a phone that are far apart can't always reach each other directly. The relay is a small Cloudflare Worker with one Durable Object (a "room") per paired Mac and phone. Each side opens a WebSocket to its room, and the room passes frames from one side to the other.

- Frames are opaque. They are already sealed with the link's session keys before they reach the relay.
- A frame is at most 64 KB. Only small items use the relay: wake and address exchange for the direct path (P3.5), and clipboard text, notifications or a text reply when no direct path forms. Files and Phone Screen never use it.
- If the other side isn't connected, the room holds the frame for up to 60 s, for a side that is waking up. It holds at most 32 frames or 256 KB per side and drops anything over that. Held frames are deleted when they are delivered or when they expire. When a side opens a new socket, whatever it sent on its old one that is still held is dropped: those are the leftovers of a session that has ended, and would break the next handshake. Frames held *for* that side are kept and sent to it, oldest first (`src/hold.js`; `node relay/test/held.mjs`).
- The room answers a text `ping` with `pong` without waking up, using Cloudflare's WebSocket hibernation.

Connect: `GET /v1/room/<room id>` as a WebSocket upgrade, with the headers `Authorization: Bearer <token>` and `Ferry-Side: mac|phone`. After that, send only binary frames. Each frame starts with one cleartext class byte, followed by the sealed bytes: `0` wake or control, `1` address exchange, `2` mailbox item. The relay forwards the whole frame unchanged.

## Free tier: what happens when it's busy (P3.7)

The project's relay runs on Cloudflare's free plan and is never upgraded to a paid one. The free plan allows 100,000 requests a day per account. A new connection counts as one request and an incoming message as 1/20 of one; outgoing messages are free. The day resets at 00:00 UTC.

- **Each pair** (room) may send 2,000 frames a day. After that the room closes with code 4429 and the reason "far apart is busy today; nearby works". The Mac shows that reason as it is.
- **The whole account:**

  | Share of the day's requests used | What the relay refuses |
  |---|---|
  | 70 % | Mailbox items (clipboard text, notifications, text replies) |
  | 85 % | Address exchanges for the direct path |
  | 97 % | New connections and wakes: sockets close with the same 4429 reason |

  A refused frame gets the text answer `busy:<class>` and the socket stays open. Wakes are refused last.
- **Nearby use never touches the relay**, so it keeps working whatever the relay's state.

How the count stays cheap:

- A single `Meter` Durable Object holds the account's count for the day.
- Rooms add their usage in batches of 20 requests' worth, and register once a day.
- The Worker keeps the Meter's figure in memory for 5 minutes and hands it to each new connection.
- The Meter allows for usage rooms haven't reported yet: half a batch per registered room.
- Cost: on the offline load test, the Meter adds about 7 % on top of the counted requests. Mailbox shedding started at 73 % of true use and the last close at 91 %. These are estimates until the relay runs for real (P3.4).
- See `src/policy.js`; `node relay/test/load.mjs` prints the shedding order.

The class byte is not authenticated. A pair could mislabel its own frames, but only its own daily quota is at stake. The link should reject a frame whose sealed message type doesn't match its class (P3.4).

## Auth

The room id and the token are both derived from the pair's pairing secret, each with its own HKDF label. See docs/LINK-PROTOCOL.md, "Relay auth". The relay never sees the secret.

- The first token a room receives is pinned: the room stores its SHA-256 (trust on first use).
- Every later connection must present a token with the same hash. The comparison runs in constant time. Anything else gets 401.
- Both sides of a pair use the same token. `Ferry-Side` is only a routing tag and is not authenticated: either side can derive everything the other side can.

## Waking the phone (P3.3, P3.6)

`POST /v1/push/<room>` stores the phone's FCM token or UnifiedPush endpoint. `POST /v1/wake/<room>` sends the phone a push that says only `{"t":"wake"}`. Both use the room's Bearer token. See docs/LINK-PROTOCOL.md, "Waking the phone".

Secret, set once and never in the repo:

```
npx wrangler secret put FCM_SA_JSON   # paste the whole service-account key file (JSON) of the Firebase project
```

- The key needs only the Firebase Cloud Messaging API. Create it in Google Cloud under IAM, Service accounts, with the role "Firebase Cloud Messaging API Admin".
- Without the secret, FCM wakes answer `501`. UnifiedPush wakes still work, because they need no key.
- The Worker keeps the Google OAuth token in memory for about 55 minutes, so a wake normally costs one call to Google.
- A deploy-your-own relay (below) can carry data without this secret. Phones on the github build need the project's FCM key to be woken (MASTER-PLAN P3.8); phones using UnifiedPush can be woken by any relay.

## What the relay can see

- IP addresses, connection times, frame sizes and timing.
- The room id. It is random-looking and derived from the secret, never from a name or the pair's id.
- The token while it is in transit (inside TLS). Only its hash is stored.

It can drop, delay or replay frames. It can't read or forge them, because the link's session keys seal them and the relay never has those keys.

What it stores: the token hash for each room, held frames for at most 60 s, and the phone's push target (an FCM token or a UnifiedPush endpoint URL) with the time of the last wake. The push target lets Google, or the distributor's server, link wakes to one phone. They see when the phone is woken, never what for. What its code logs: frame sizes and outcomes (delivered, held, expired, dropped) and refused logins. The code never prints payloads, room ids, IP addresses, headers or URLs. `wrangler.toml` leaves Cloudflare's own observability logging off. Even so, whoever owns the Cloudflare account can see request metadata, including the path with the room id, through Cloudflare's tools (`wrangler tail`, Logpush).

Known limits:

- Anyone can open rooms for random ids and use up the free plan's daily requests. That is part of trust on first use.
- A room's token hash is kept forever. Expiring idle rooms is an open question.

## Deploy your own (P3.8)

Anyone can run their own relay on their own free Cloudflare account, for example when the project's relay is busy. It takes about 5 minutes.

1. Make a free Cloudflare account at dash.cloudflare.com. No card is needed for the free plan (suspected; check at sign-up).
2. Get the code: `git clone` this repository and `cd ferry/relay`. You need Node.js.
3. In the Cloudflare dashboard open **Workers & Pages** once and pick your workers.dev subdomain. A new account has none, and `wrangler deploy` then stops with "You need to register a workers.dev subdomain".
4. Run `npx wrangler login`, then `npx wrangler deploy`. Wrangler is downloaded on first use. Keep your account id out of the repo: Wrangler asks for it, or you can set `CLOUDFLARE_ACCOUNT_ID` in your shell.
5. Copy the URL Wrangler prints, for example `https://ferry-relay.<your-subdomain>.workers.dev`, and change `https://` to `wss://`.
6. On the Mac: Ferry window → **Far-Apart Relay…**, paste the `wss://` address. The phone gets it from the Mac over the link. Sessions on the old relay end on both sides, and the phone joins the new one the next time it is far away.

Only the data part moves to your relay. Waking a sleeping phone still goes through the project's Worker, because that Worker holds the Firebase key and the key can't be shared. The Mac keeps that wake relay apart from the room relay; a relay without the key answers wakes with nothing, so the Mac never sends them there. (UnifiedPush wakes, for phones without Google, need no key, but still go through the project's Worker for now.) Your relay sees only the room id, sizes, timing and IP addresses, as above.

Before you publish, you can run `npm install` and then `npm run check` (TypeScript), and `node test/load.mjs` (no install needed).

TODO (P3.8): add a "Deploy to Cloudflare" button once its current URL format is confirmed from Cloudflare's docs.

Tested 12-13 on a brand-new free account: deploy works with SQLite-backed Durable Objects on the free plan, and a phone on mobile data linked through it, then moved to the direct path.

Still to confirm: that no Cloudflare log keeps the request path (the room id) unless someone turns it on; that a frame sent on the accepted socket before the 101 response reaches the client (`flush` in `src/index.ts`); and that the logs show only sizes.
