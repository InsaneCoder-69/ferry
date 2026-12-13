// Waking the phone (P3.3, P3.6): drives src/push.js with plain node, a freshly generated RSA test key and a fake
// fetch (no network).   node relay/test/wake.mjs
import { webcrypto } from "node:crypto";
import {
  FCM_SCOPE, OAUTH_URL, TOKEN_CACHE_MS, WAKE_BODY, b64url, endpointProblem, fcmMessage, jwtClaims, parsePushTarget,
  parseServiceAccount, pemToPkcs8, sendWake, signJwt, tokenCache,
} from "../src/push.js";

const subtle = webcrypto.subtle;
let checks = 0, bad = 0;
const check = (ok, what) => { checks++; if (!ok) { bad++; console.log("FAIL: " + what); } };

// A throwaway key, exported the way a service-account file carries it: PKCS#8 PEM inside JSON, newlines as "\n".
const kp = await subtle.generateKey({ name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]),
  hash: "SHA-256" }, true, ["sign", "verify"]);
const der = new Uint8Array(await subtle.exportKey("pkcs8", kp.privateKey));
const b64 = Buffer.from(der).toString("base64").match(/.{1,64}/g).join("\n");
const pem = `-----BEGIN PRIVATE KEY-----\n${b64}\n-----END PRIVATE KEY-----\n`;
const saFile = JSON.stringify({ type: "service_account", project_id: "example-ferry-project",
  client_email: "relay@example-ferry-project.iam.gserviceaccount.com", private_key: pem });
check(saFile.includes("\\n"), "key file JSON carries escaped newlines, as real ones do");
const sa = parseServiceAccount(saFile);
check(sa.project_id === "example-ferry-project", "service account parsed");
check(pemToPkcs8(pem.replace(/\n/g, "\\n")).length === der.length, "PEM with literal \\n escapes decodes too");
let threw = false; try { parseServiceAccount("{}"); } catch { threw = true; }
check(threw, "a key file without fields is refused");

// JWT: claims, header and a signature that verifies with the public key.
const now = 1_800_000_000_000;
const jwt = await signJwt(sa, now / 1000, subtle);
const [h, c, s] = jwt.split(".");
const dec = (x) => JSON.parse(Buffer.from(x, "base64url").toString());
check(dec(h).alg === "RS256" && dec(h).typ === "JWT", "JWT header RS256");
const cl = dec(c);
check(cl.iss === sa.client_email && cl.scope === FCM_SCOPE && cl.aud === OAUTH_URL, "JWT iss/scope/aud");
check(cl.iat === now / 1000 && cl.exp === now / 1000 + 3600, "JWT valid one hour");
check(JSON.stringify(cl) === JSON.stringify(jwtClaims(sa, now / 1000)), "JWT claims = jwtClaims()");
check(!/[+/=]/.test(jwt), "JWT is base64url without padding");
const ok = await subtle.verify("RSASSA-PKCS1-v1_5", kp.publicKey, Buffer.from(s, "base64url"), new TextEncoder().encode(`${h}.${c}`));
check(ok, "JWT signature verifies with the public key");
check(b64url(new Uint8Array([0xfb, 0xff])) === "-_8", "b64url alphabet");

// Fake network: records requests, answers by URL.
function fakeNet(answer) {
  const log = [];
  const f = async (url, init) => { log.push({ url, init }); return answer(url, init, log.length); };
  return { f, log };
}
const res = (status, body = "") => new Response(typeof body === "string" ? body : JSON.stringify(body), { status });

// OAuth token cached ~55 min, then refreshed.
let clock = now;
const net = fakeNet((url) => url === OAUTH_URL ? res(200, { access_token: `at-${clock}`, expires_in: 3599 }) : res(200, "{}"));
const cache = tokenCache({ fetch: net.f, subtle, now: () => clock });
const t1 = await cache.get(sa);
check(net.log.length === 1 && net.log[0].init.method === "POST", "first wake fetches an OAuth token");
check(/grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=[\w-]+\.[\w-]+\.[\w-]+$/.test(net.log[0].init.body), "OAuth request is a JWT-bearer grant");
clock += 54 * 60_000;
check(await cache.get(sa) === t1 && net.log.length === 1, "token reused within 55 min");
clock += 2 * 60_000;
check(await cache.get(sa) !== t1 && net.log.length === 2, "token refreshed after 55 min");
check(TOKEN_CACHE_MS === 55 * 60_000, "cache time 55 min");

// FCM wake: one OAuth + one send, high-priority data message with only t=wake.
const token = "fAKEtoken_" + "x".repeat(140) + ":APA91b-test";
clock = now;
const fcmNet = fakeNet((url) => url === OAUTH_URL ? res(200, { access_token: "at", expires_in: 3600 }) : res(200, { name: "projects/x/messages/1" }));
const fcmCache = tokenCache({ fetch: fcmNet.f, subtle, now: () => clock });
let r = await sendWake({ kind: "fcm", token }, { fetch: fcmNet.f, cache: fcmCache, sa });
check(r.ok && r.status === 200 && !r.gone, "fcm wake sent");
const send = fcmNet.log[1];
check(send.url === "https://fcm.googleapis.com/v1/projects/example-ferry-project/messages:send", "fcm v1 send URL");
check(send.init.headers.Authorization === "Bearer at", "fcm send carries the OAuth token");
const msg = JSON.parse(send.init.body);
check(JSON.stringify(msg) === JSON.stringify(fcmMessage(token)), "fcm body = fcmMessage()");
check(msg.message.android.priority === "HIGH" && JSON.stringify(msg.message.data) === '{"t":"wake"}' && !msg.message.notification,
  "high priority, data only, nothing but t=wake");
r = await sendWake({ kind: "fcm", token }, { fetch: fcmNet.f, cache: fcmCache, sa });
check(fcmNet.log.length === 3, "second wake reuses the OAuth token (one request)");

// FCM: unregistered token is "gone"; a 401 refreshes the token once; no key = 501.
const goneNet = fakeNet((url) => url === OAUTH_URL ? res(200, { access_token: "at", expires_in: 3600 })
  : res(404, { error: { status: "NOT_FOUND", details: [{ errorCode: "UNREGISTERED" }] } }));
r = await sendWake({ kind: "fcm", token }, { fetch: goneNet.f, cache: tokenCache({ fetch: goneNet.f, subtle, now: () => clock }), sa });
check(!r.ok && r.gone && r.status === 404, "unregistered FCM token -> gone");
const n400 = fakeNet((url) => url === OAUTH_URL ? res(200, { access_token: "at", expires_in: 3600 })
  : res(400, { error: { details: [{ errorCode: "UNREGISTERED" }] } }));
r = await sendWake({ kind: "fcm", token }, { fetch: n400.f, cache: tokenCache({ fetch: n400.f, subtle, now: () => clock }), sa });
check(r.gone, "400 UNREGISTERED -> gone");
const n401 = fakeNet((url, init, n) => url === OAUTH_URL ? res(200, { access_token: `at${n}`, expires_in: 3600 })
  : res(init.headers.Authorization === "Bearer at1" ? 401 : 200, "{}"));
r = await sendWake({ kind: "fcm", token }, { fetch: n401.f, cache: tokenCache({ fetch: n401.f, subtle, now: () => clock }), sa });
check(r.ok && n401.log.length === 4, "401 -> new OAuth token, one retry");
const none = fakeNet(() => res(500));
r = await sendWake({ kind: "fcm", token }, { fetch: none.f, cache: tokenCache({ fetch: none.f, subtle, now: () => clock }), sa: null });
check(r.status === 501 && none.log.length === 0, "no FCM_SA_JSON -> 501, nothing sent");

// UnifiedPush wake: a plain POST of {"t":"wake"} to the endpoint, no redirects followed; 404/410 = gone.
const ep = "https://push.example.org/up/AbCdEf123";
const upNet = fakeNet(() => res(201));
r = await sendWake({ kind: "up", url: ep }, { fetch: upNet.f, cache: null, sa: null });
check(r.ok && upNet.log[0].url === ep && upNet.log[0].init.body === WAKE_BODY, "up wake POSTs {t:wake} to the endpoint");
check(upNet.log[0].init.redirect === "manual" && upNet.log[0].init.headers.Urgency === "high", "up: no redirects, urgent");
for (const st of [404, 410]) {
  r = await sendWake({ kind: "up", url: ep }, { fetch: fakeNet(() => res(st)).f, cache: null, sa: null });
  check(r.gone && !r.ok, `up ${st} -> gone`);
}
r = await sendWake({ kind: "up", url: ep }, { fetch: fakeNet(() => res(302)).f, cache: null, sa: null });
check(!r.ok && !r.gone, "up redirect is a failure, not followed");
const badNet = fakeNet(() => res(200));
r = await sendWake({ kind: "up", url: "https://127.0.0.1/x" }, { fetch: badNet.f, cache: null, sa: null });
check(!r.ok && badNet.log.length === 0, "stored bad endpoint is never fetched");

// Registering a target: FCM wins over UP; empty clears; endpoints checked.
check(parsePushTarget({ fcm: token, up: ep }).target.kind === "fcm", "both given -> FCM");
check(parsePushTarget({ fcm: "", up: ep }).target.url === ep, "UP endpoint stored");
check(parsePushTarget({ fcm: "", up: "" }).target === null, "both empty -> clear");
check(parsePushTarget({}).target === null, "{} -> clear");
check(!!parsePushTarget({ fcm: "short" }).error, "short FCM token refused");
check(!!parsePushTarget({ fcm: "bad token with spaces " + "x".repeat(30) }).error, "FCM token with spaces refused");
check(!!parsePushTarget([]).error && !!parsePushTarget(null).error, "non-object body refused");
const refused = ["http://push.example.org/x", "https://user:pw@push.example.org/x", "https://push.example.org:8443/x",
  "https://127.0.0.1/x", "https://[::1]/x", "https://10.0.0.1/x", "https://localhost/x", "https://relay.localhost/x",
  "https://printer.local/x", "https://intranet/x", "https://metadata.internal/x", "https://0x7f000001/x",
  "https://2130706433/x", "not a url", "https://push.example.org/" + "a".repeat(2100)];
for (const u of refused) check(endpointProblem(u) !== "" && !!parsePushTarget({ up: u }).error, `endpoint refused: ${u.slice(0, 40)}`);
for (const u of [ep, "https://ntfy.example.net/upAbC?up=1", "https://push.example.org:443/x"]) check(endpointProblem(u) === "", `endpoint ok: ${u}`);

// 12-13: the token survives a new isolate through the store; a 401 skips the stored token.
{
  let saved = null, fetches = 0;
  const store = { load: async () => saved, save: async (v) => { saved = v; } };
  const net1 = { f: async (u) => { if (u === OAUTH_URL) { fetches++; return new Response(JSON.stringify({ access_token: "T" + fetches, expires_in: 3600 })); } return new Response("{}"); } };
  const iso1 = tokenCache({ fetch: net1.f, subtle, now: () => clock });
  check(await iso1.get(sa, store) === "T1" && fetches === 1, "store: first get fetches and saves");
  const iso2 = tokenCache({ fetch: net1.f, subtle, now: () => clock });
  check(await iso2.get(sa, store) === "T1" && fetches === 1, "store: a new isolate reuses the saved token, no fetch");
  iso2.clear(); check(await iso2.get(sa, store, true) === "T2" && fetches === 2, "store: fresh (after a 401) fetches a new token");
  const late = tokenCache({ fetch: net1.f, subtle, now: () => clock + 3600_000 });
  check(await late.get(sa, store) === "T3", "store: an expired saved token is not used");
  const broken = { load: async () => { throw new Error("x"); }, save: async () => { throw new Error("x"); } };
  check(await tokenCache({ fetch: net1.f, subtle, now: () => clock }).get(sa, broken) === "T4", "store: a failing store only costs a fetch");
}
console.log(`wake.mjs: ${checks} checks, ${bad} failed`);
if (bad) process.exit(1);

