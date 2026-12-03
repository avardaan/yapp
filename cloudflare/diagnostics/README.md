# yapp-diagnostics

Cloudflare Worker that receives opt-in diagnostic events from yapp and writes
them to Workers Logs. Endpoint: `POST https://yapp-diagnostics.yappbyzeroslop.workers.dev/v1/events`.

Request: header `x-yapp-key: <INGEST_KEY>`, JSON body:

```json
{
  "installation_id": "uuid", "app_version": "0.1.7", "build": "8", "os": "26.1",
  "events": [{ "timestamp": 1764600000000, "elapsed_ms": 12.3, "app_session": "uuid",
               "dictation": "uuid or null", "category": "Insertion", "event": "insertion.result",
               "severity": "normal", "fields": { "chars": "42" } }]
}
```

The Worker drops any event that doesn't match this shape (malformed keys or
IDs) and cuts field values longer than 100 characters to 97 plus "...". It logs
one JSON line per accepted event and keeps no IP addresses or request headers.
Limits are 128 KB and 200 events per request, 30 requests per installation and
60 per network address each minute. The address is used only as a rate-limit
key.

Read logs: Cloudflare dashboard → Workers & Pages → yapp-diagnostics →
Observability, filter by `installation_id`. Free-plan retention is 3 days.

Deploy from `~/personal` only, with the token from Keychain:

```bash
cd cloudflare/diagnostics
CLOUDFLARE_API_TOKEN="$(security find-generic-password -a "$USER" -s cloudflare-personal-api-token -w)" npx -y wrangler@4 deploy
```

The ingest key is a Worker secret (`wrangler secret put INGEST_KEY`) and a copy
is kept in Keychain as `yapp-diagnostics-ingest-key`. It only allows writing
events, never reading them.
