# Ferry relay

**Status: untested: needs D1 account.** The code has been syntax-checked only. It has not been type-checked, run or deployed. Who owns the project's Cloudflare account is owner decision D1 (docs/MASTER-PLAN.md).

## What it does

A Mac and a phone that are far apart can't always reach each other directly. The relay is a small Cloudflare Worker with one Durable Object (a "room") per paired Mac and phone. Each side opens a WebSocket to its room, and the room passes frames from one side to the other.

- Frames are opaque. They are already sealed with the link's session keys before they reach the relay.
- A frame is at most 64 KB. Only small items use the relay: wake and address exchange for the direct path (P3.5), and clipboard text, notifications or a text reply when no direct path forms. Files and Phone Screen never use it.
- If the other side isn't connected, the room holds the frame for up to 60 s, for a side that is waking up. It holds at most 32 frames or 256 KB per side and drops anything over that. Held frames are deleted when they are delivered or when they expire.
- The room answers a text `ping` with `pong` without waking up, using Cloudflare's WebSocket hibernation.

Connect: `GET /v1/room/<room id>` as a WebSocket upgrade, with the headers `Authorization: Bearer <token>` and `Ferry-Side: mac|phone`. After that, send only binary frames.

## Auth

The room id and the token are both derived from the pair's pairing secret, each with its own HKDF label. See docs/LINK-PROTOCOL.md, "Relay auth". The relay never sees the secret.

- The first token a room receives is pinned: the room stores its SHA-256 (trust on first use).
- Every later connection must present a token with the same hash. The comparison runs in constant time. Anything else gets 401.
- Both sides of a pair use the same token. `Ferry-Side` is only a routing tag and is not authenticated: either side can derive everything the other side can.

## What the relay can see

- IP addresses, connection times, frame sizes and timing.
- The room id. It is random-looking and derived from the secret, never from a name or the pair's id.
- The token while it is in transit (inside TLS). Only its hash is stored.

It can drop, delay or replay frames. It can't read or forge them, because the link's session keys seal them and the relay never has those keys.

What it stores: the token hash for each room, and held frames for at most 60 s. What its code logs: frame sizes and outcomes (delivered, held, expired, dropped) and refused logins. The code never prints payloads, room ids, IP addresses, headers or URLs. `wrangler.toml` leaves Cloudflare's own observability logging off. Even so, whoever owns the Cloudflare account can see request metadata, including the path with the room id, through Cloudflare's tools (`wrangler tail`, Logpush).

Known limits:

- Anyone can open rooms for random ids and use up the free plan's daily requests. That is part of trust on first use.
- A room's token hash is kept forever. Expiring idle rooms is an open question.

## Deploy your own

This is pending owner decision D1. Nothing in this folder has been installed or deployed.

1. Get a free Cloudflare account. Durable Objects on the free plan need the SQLite backend: `wrangler.toml` already uses `new_sqlite_classes`. **Confirm this at deploy.**
2. In `relay/`, run `npm install` (this installs wrangler, TypeScript and @cloudflare/workers-types), then `npm run check`.
3. Run `npx wrangler login`, then `npm run deploy`. Leave the account id out of the repo. Wrangler asks for it, or you can set `CLOUDFLARE_ACCOUNT_ID` in your shell.
4. Point Ferry at your Worker's URL. That setting arrives with P3.4.

Confirm at deploy: SQLite-backed Durable Objects on the free plan; that no Cloudflare log keeps the request path (the room id) unless someone turns it on; that a frame sent on the accepted socket before the 101 response reaches the client (`flush` in `src/index.ts`); and that the logs show only sizes.
