// Ferry relay: waking the phone (P3.3 FCM, P3.6 UnifiedPush). Plain JavaScript with injected fetch / WebCrypto, so
// relay/test/wake.mjs runs it with plain `node` and a fake fetch. Used by src/index.ts.
//
// A room stores at most one push target for its phone, registered by either side of the pair:
//   {kind: "fcm", token}  - a Firebase Cloud Messaging registration token (github build on a phone with Play services)
//   {kind: "up",  url}    - a UnifiedPush endpoint, an https URL on the person's distributor server (fdroid build)
// A wake sends only {t: "wake"}: no content, no room id, nothing about the pair goes to Google or the distributor.

export const FCM_SCOPE = "https://www.googleapis.com/auth/firebase.messaging";
export const OAUTH_URL = "https://oauth2.googleapis.com/token"; // fixed: never taken from the key file
export const TOKEN_CACHE_MS = 55 * 60_000; // Google's access tokens last 60 min
export const WAKE_BODY = JSON.stringify({ t: "wake" });
export const WAKE_TTL_S = 60; // a wake older than this is useless: the Mac has given up by then
export const WAKE_MIN_GAP_MS = 5_000; // per room: one wake per 5 s at most (the phone takes ~2-7 s to come up)
export const MAX_ENDPOINT = 2048;

const FCM_TOKEN_RE = /^[A-Za-z0-9_:.\-]{20,4096}$/;

/**
 * The body of POST /v1/push/<room>: {"fcm": "<token>"} or {"up": "<https url>"}; both may be given (the phone's
 * push_token message carries both fields) and FCM wins; neither (or both empty) clears the target.
 * Returns {target} (target null = clear) or {error}.
 */
export function parsePushTarget(body) {
  if (body === null || typeof body !== "object" || Array.isArray(body)) return { error: "body must be a JSON object" };
  const fcm = typeof body.fcm === "string" ? body.fcm.trim() : "";
  const up = typeof body.up === "string" ? body.up.trim() : "";
  if (fcm) {
    if (!FCM_TOKEN_RE.test(fcm)) return { error: "bad fcm token" };
    return { target: { kind: "fcm", token: fcm } };
  }
  if (up) {
    const why = endpointProblem(up);
    if (why) return { error: why };
    return { target: { kind: "up", url: up } };
  }
  return { target: null };
}

/**
 * Why a UnifiedPush endpoint is refused, or "" if it is fine. The relay POSTs to it, so it must not reach anything
 * but a public https server: https only, default port, no user:password, no IP literals, no local names.
 */
export function endpointProblem(s) {
  if (typeof s !== "string" || s.length > MAX_ENDPOINT) return "endpoint too long";
  let u;
  try { u = new URL(s); } catch { return "endpoint is not a URL"; }
  if (u.protocol !== "https:") return "endpoint must be https";
  if (u.username || u.password) return "endpoint must not carry a user or password";
  if (u.port !== "") return "endpoint must use the default https port";
  const h = u.hostname.toLowerCase();
  if (h.startsWith("[") || /^[0-9.]+$/.test(h) || /^0x/i.test(h)) return "endpoint must be a host name, not an address";
  if (!h.includes(".") || h === "localhost" || /\.(localhost|local|internal|lan|home|arpa|test|invalid)$/.test(h)) {
    return "endpoint must be a public host name";
  }
  return "";
}

/** The FCM HTTP v1 message: data only, high priority (allowed: it leads to a user-visible link), short TTL. */
export function fcmMessage(token) {
  return { message: { token, data: { t: "wake" }, android: { priority: "HIGH", ttl: `${WAKE_TTL_S}s` } } };
}

// --- service account key and the OAuth token -------------------------------------------------------------------

/** Parses the FCM_SA_JSON secret (a Google service-account key file). Returns {client_email, private_key, project_id}. */
export function parseServiceAccount(json) {
  let j;
  try { j = typeof json === "string" ? JSON.parse(json) : json; } catch { throw new Error("FCM_SA_JSON is not JSON"); }
  for (const k of ["client_email", "private_key", "project_id"]) {
    if (typeof j?.[k] !== "string" || !j[k]) throw new Error(`FCM_SA_JSON has no ${k}`);
  }
  if (!/^[a-z0-9-]{4,40}$/.test(j.project_id)) throw new Error("FCM_SA_JSON project_id looks wrong");
  return { client_email: j.client_email, private_key: j.private_key, project_id: j.project_id };
}

/** PEM "-----BEGIN PRIVATE KEY-----" (PKCS#8) to DER bytes; accepts the literal "\n" escapes key files carry. */
export function pemToPkcs8(pem) {
  const body = pem.replace(/\\n/g, "\n").replace(/-----(BEGIN|END) PRIVATE KEY-----/g, "").replace(/\s+/g, "");
  if (!/^[A-Za-z0-9+/]+=*$/.test(body)) throw new Error("private_key is not a PKCS#8 PEM");
  return Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
}

export function b64url(bytes) {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

const utf8 = (s) => new TextEncoder().encode(s);

/** JWT claims for Google's OAuth "JWT bearer" grant, valid one hour from `nowSec`. */
export function jwtClaims(sa, nowSec) {
  return { iss: sa.client_email, scope: FCM_SCOPE, aud: OAUTH_URL, iat: nowSec, exp: nowSec + 3600 };
}

/** The signed assertion: base64url(header).base64url(claims).base64url(RS256 signature). */
export async function signJwt(sa, nowSec, subtle) {
  const key = await subtle.importKey("pkcs8", pemToPkcs8(sa.private_key), { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false, ["sign"]);
  const input = `${b64url(utf8(JSON.stringify({ alg: "RS256", typ: "JWT" })))}.${b64url(utf8(JSON.stringify(jwtClaims(sa, nowSec))))}`;
  const sig = new Uint8Array(await subtle.sign("RSASSA-PKCS1-v1_5", key, utf8(input)));
  return `${input}.${b64url(sig)}`;
}

/**
 * One OAuth access token per isolate, reused ~55 min (so a wake costs one FCM call, not two). `deps` = {fetch,
 * subtle, now}; injected so the test can fake them.
 */
export function tokenCache(deps) {
  let cached = { token: "", until: 0, who: "" };
  return {
    // `store` (optional, {load, save}): keeps the token across isolates. Cloudflare drops an idle isolate's memory, so
    // with sparse wakes the memory cache alone missed almost every time (12-13 live: 37 token fetches for 39 wakes).
    // `fresh`: skip the store (after a 401 the stored token is the bad one).
    async get(sa, store, fresh = false) {
      const now = deps.now();
      if (cached.token && cached.who === sa.client_email && now < cached.until) return cached.token;
      if (store && !fresh) {
        try {
          const s = await store.load();
          if (s && typeof s.token === "string" && s.who === sa.client_email && now < s.until) { cached = s; return s.token; }
        } catch { /* the store is a speed-up only */ }
      }
      const assertion = await signJwt(sa, Math.floor(now / 1000), deps.subtle);
      const r = await deps.fetch(OAUTH_URL, {
        method: "POST",
        headers: { "Content-Type": "application/x-www-form-urlencoded" },
        body: `grant_type=${encodeURIComponent("urn:ietf:params:oauth:grant-type:jwt-bearer")}&assertion=${assertion}`,
      });
      if (!r.ok) throw new Error(`oauth ${r.status}`);
      const j = await r.json();
      if (typeof j.access_token !== "string") throw new Error("oauth: no access_token");
      const life = Math.min(TOKEN_CACHE_MS, Math.max(60, Number(j.expires_in) - 300) * 1000);
      cached = { token: j.access_token, until: now + life, who: sa.client_email };
      if (store) { try { await store.save(cached); } catch { /* next wake fetches again */ } }
      return cached.token;
    },
    clear() { cached = { token: "", until: 0, who: "" }; },
  };
}

/**
 * Sends one wake to `target`. Returns {ok, status, gone}: `gone` means the token or endpoint no longer exists and
 * the room should forget it. Only the status ever goes back to the caller, never a response body.
 * `deps` = {fetch, cache (tokenCache), sa (parsed service account, or null when FCM is not configured)}.
 */
export async function sendWake(target, deps) {
  if (target.kind === "fcm") {
    if (!deps.sa) return { ok: false, status: 501, gone: false };
    let bearer = await deps.cache.get(deps.sa, deps.store);
    const send = (b) => deps.fetch(`https://fcm.googleapis.com/v1/projects/${deps.sa.project_id}/messages:send`, {
      method: "POST",
      headers: { Authorization: `Bearer ${b}`, "Content-Type": "application/json" },
      body: JSON.stringify(fcmMessage(target.token)),
    });
    let r = await send(bearer);
    if (r.status === 401) { deps.cache.clear(); bearer = await deps.cache.get(deps.sa, deps.store, true); r = await send(bearer); }
    let gone = r.status === 404;
    if (!r.ok && !gone && r.status === 400) {
      // An unregistered or malformed token is a 400 with errorCode UNREGISTERED / INVALID_ARGUMENT on the token.
      try { gone = /UNREGISTERED/.test(await r.text()); } catch { /* keep the token */ }
    }
    return { ok: r.ok, status: r.status, gone };
  }
  if (target.kind === "up") {
    if (endpointProblem(target.url)) return { ok: false, status: 400, gone: true };
    const r = await deps.fetch(target.url, {
      method: "POST",
      redirect: "manual",
      headers: { "Content-Type": "application/json", TTL: String(WAKE_TTL_S), Urgency: "high" },
      body: WAKE_BODY,
    });
    return { ok: r.status >= 200 && r.status < 300, status: r.status, gone: r.status === 404 || r.status === 410 };
  }
  return { ok: false, status: 400, gone: true };
}
