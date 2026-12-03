// yapp diagnostics ingest. Accepts batches of opt-in diagnostic events from the
// app and writes each accepted event as one JSON line to Workers Logs.
// Anything that does not match the allowlisted shape is dropped, never stored.

const MAX_BODY_BYTES = 128 * 1024;
const MAX_EVENTS = 200;
const MAX_FIELDS = 32;
const MAX_VALUE_CHARS = 100; // longer values are cut to 97 characters plus "..."

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const NAME = /^[A-Za-z][A-Za-z0-9_.]{0,63}$/; // categories are capitalized, e.g. "Dictation"
const FIELD_KEY = /^[a-z][a-z0-9_]{0,39}$/;
const VERSION = /^[0-9A-Za-z.\-]{1,24}$/;
const SEVERITIES = new Set(["normal", "error", "fault"]);

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname !== "/v1/events") return new Response(null, { status: 404 });
    if (request.method !== "POST") return new Response(null, { status: 405 });
    if (!env.INGEST_KEY || !sameKey(request.headers.get("x-yapp-key"), env.INGEST_KEY)) {
      return new Response(null, { status: 401 });
    }

    const raw = await request.arrayBuffer();
    if (raw.byteLength > MAX_BODY_BYTES) return new Response(null, { status: 413 });

    let batch;
    try {
      batch = JSON.parse(new TextDecoder().decode(raw));
    } catch {
      return new Response(null, { status: 400 });
    }

    const installationID = lower(batch?.installation_id);
    if (!UUID.test(installationID) || !Array.isArray(batch.events)) return new Response(null, { status: 400 });

    // Installation IDs are chosen by the client, so also limit per network
    // address. The address is only used as a rate-limit key and is never logged.
    const address = request.headers.get("cf-connecting-ip") ?? "unknown";
    for (const [limiter, key] of [[env.INSTALLATION_LIMITER, installationID], [env.ADDRESS_LIMITER, address]]) {
      if (limiter && !(await limiter.limit({ key })).success) return new Response(null, { status: 429 });
    }

    const context = {
      installation_id: installationID,
      app_version: VERSION.test(batch.app_version) ? batch.app_version : "unknown",
      build: VERSION.test(batch.build) ? batch.build : "unknown",
      os: VERSION.test(batch.os) ? batch.os : "unknown",
    };

    let accepted = 0;
    for (const input of batch.events.slice(0, MAX_EVENTS)) {
      const event = clean(input);
      if (!event) continue;
      console.log(JSON.stringify({ ...context, ...event }));
      accepted++;
    }
    const dropped = batch.events.length - accepted;
    return Response.json({ accepted, dropped }, { status: 202 });
  },
};

function clean(e) {
  if (!e || typeof e !== "object") return null;
  if (!Number.isFinite(e.timestamp) || !NAME.test(e.category) || !NAME.test(e.event)) return null;
  if (!UUID.test(lower(e.app_session))) return null;
  if (e.dictation != null && !UUID.test(lower(e.dictation))) return null;

  const fields = {};
  const entries = Object.entries(e.fields && typeof e.fields === "object" ? e.fields : {});
  for (const [key, value] of entries.slice(0, MAX_FIELDS)) {
    if (!FIELD_KEY.test(key) || typeof value !== "string") continue;
    fields[key] = value.length > MAX_VALUE_CHARS ? value.slice(0, MAX_VALUE_CHARS - 3) + "..." : value;
  }

  return {
    timestamp: Math.trunc(e.timestamp),
    elapsed_ms: Number.isFinite(e.elapsed_ms) ? Math.round(e.elapsed_ms) : null,
    app_session: lower(e.app_session),
    dictation: e.dictation == null ? null : lower(e.dictation),
    category: e.category,
    event: e.event,
    severity: SEVERITIES.has(e.severity) ? e.severity : "normal",
    fields,
  };
}

function lower(value) {
  return typeof value === "string" ? value.toLowerCase() : "";
}

// Constant-time comparison so the key cannot be guessed byte by byte from timing.
function sameKey(given, expected) {
  if (typeof given !== "string") return false;
  const a = new TextEncoder().encode(given);
  const b = new TextEncoder().encode(expected);
  let diff = a.length ^ b.length;
  for (let i = 0; i < b.length; i++) diff |= (a[i] ?? 0) ^ b[i];
  return diff === 0;
}
