# DployGo notification gateway

One deployable Go service, with an embedded HTML management dashboard and a Dokploy-to-FCM adapter. The default HTTPS base is `https://notify-dploygo.billnice.it`; the operator must deploy and configure that origin, DNS and HTTPS separately. Direct phone delivery is not exposed to arbitrary senders.

## Deploy

### Docker Compose and Dokploy

In Dokploy, select the repository and set the Compose path to `./notification-gateway/compose.yaml`. Copy the settings from `.env.example` into the deployment environment. Set `FCM_CREDENTIALS_BASE64` to the entire Firebase service account JSON encoded as one line. On macOS, run `openssl base64 -A -in fcm.json | pbcopy` and paste into Dokploy. Treat this value as a secret. Set `FCM_PROJECT_ID` and generate `STATE_ENCRYPTION_KEY` once with `openssl rand -base64 32`. Back up this key separately and keep it unchanged across deployments.

Route your HTTPS domain to service `notification-gateway` on HTTP port `8080`. Set `PUBLIC_BASE_URL` to the matching HTTPS origin. Compose publishes no host port. Keep one replica and stop the old instance before starting a replacement against the same volume.

For standalone Compose, run from this directory.

```sh
cp -n .env.example .env
# Fill in .env as described above before starting.
docker compose config --quiet
docker compose up -d --build --wait
docker compose exec notification-gateway wget -qO- http://127.0.0.1:8080/readyz
```

For file-based deployments, leave `FCM_CREDENTIALS_BASE64` empty and run `docker compose -f compose.yaml -f compose.file.yaml up -d --build --wait`. The override mounts `FCM_HOST_FILE` (default `./fcm.json`) read-only. Ensure UID 10001 can read it. In Dokploy you can instead mount the file at `/run/secrets/fcm.json` and set `FCM_CREDENTIALS_FILE` in the container environment.

Connect your reverse proxy to the Compose network. The named volume `gateway-data` stores registrations and queued notifications. Avoid `docker compose down -v` unless you intend to erase that state.

### Build and configuration

Build using `go build -trimpath .` (Go 1.25 or newer as specified in go.mod), or `docker build -t dploygo-notification-gateway .` using this directory as build context. Deploy one instance behind an HTTPS reverse proxy. Mount a persistent writable volume at /data owned by UID 10001, and configure:

| Variable | Required | Meaning |
|---|---|---|
| PUBLIC_BASE_URL | optional | HTTPS origin (no paths, defaults to https://notify-dploygo.billnice.it) |
| LISTEN_ADDR | optional | HTTP listen address (default :8080); ingress must terminate HTTPS |
| STATE_FILE | optional | Docker defaults to /data/state.json; locally ./data/state.json |
| STATE_ENCRYPTION_KEY | yes | Base64-encoded 32-byte random key; generate with `openssl rand -base64 32`; keep separate from volume and back up securely |
| FCM_PROJECT_ID | yes | Firebase project linked to the official Android/iOS applications |
| FCM_CREDENTIALS_BASE64 | one of two | Standard base64 of the entire service account JSON |
| FCM_CREDENTIALS_FILE | one of two | Path to service account JSON; use least-privilege messaging permissions; never commit or embed it |
| OIDC_ISSUER | management | HTTPS OIDC issuer |
| OIDC_CLIENT_ID | management | Confidential web client ID |
| OIDC_CLIENT_SECRET | management | Client secret |
| OIDC_ADMIN_EMAILS | management | Comma-separated explicit allowlist of verified email addresses |
| SHOW_REGISTERED_DEVICES | optional | true enables device IDs/platform/timestamps in admin; false by default |
| MAX_DEVICES | optional | Default 10000 (1–100000); set conservative capacity and monitor volume |
| ENROLLMENT_TOKEN | optional | At least 32 characters; require X-Enrollment-Token on device registration when set. Do not embed into public apps. |

Register the OIDC redirect URI `https://notify-dploygo.billnice.it/oidc/callback` (or your own origin). All four OIDC settings must be valid together, otherwise startup fails; when none are configured, management and metrics are disabled. The admin session is an opaque HttpOnly Secure SameSite cookie (eight-hour expiry, invalidated on restart). OIDC authorization-code flow verifies issuer, audience, signature, expiry, nonce and verified allowlisted email, with state and PKCE. Revocation POSTs require session and CSRF token. Use OIDC accounts protected by MFA.

### Delivery diagnostics

The gateway writes structured JSON logs to stdout; view the container logs in Dokploy or run:

```sh
docker compose logs -f notification-gateway
```

Set `LOG_LEVEL=DEBUG` (default `INFO`) to include successful status requests and whether a native event contains an application/server and project name (not their values). An incoming API request records its route template, response status, safe reason, duration and generated request ID. Accepted events record a job ID; use it to correlate queue, sending, retry, drop and FCM acceptance. FCM results report only a safe error code/HTTP status (e.g. `UNREGISTERED`, `SENDER_ID_MISMATCH`, `THIRD_PARTY_AUTH_ERROR`, `oauth_token_failed`). No raw webhook body, application names, IP, tokens, error messages or credentials are logged. FCM acceptance is not proof of device display. Startup logs include counts of registered devices, subscriptions and queued jobs; unexpected zero counts after a deployment may indicate a missing persistent state volume. Keep the existing volume and encryption key when redeploying.

Open /admin for aggregate status, queued/success/failed counts, subscriptions and revoke controls. /metrics exposes aggregate Prometheus text to an authenticated OIDC browser session only; for automated scraping use a separately authenticated metrics adapter, not a public metrics route. /healthz and /readyz verify process availability; they do not prove external FCM connectivity.

## Public API

All bodies are application/json, maximum 32 KiB. No access tokens are returned after creation, and responses contain fixed safe errors without input data.

| Method / path | Authentication | Request and response |
|---|---|---|
| POST /v1/devices/register | optional enrollment header | `{"pushToken":"FCM registration token","platform":"ios"}` → 201 `{"deviceId":"…","managementToken":"…"}` |
| PATCH /v1/devices/{deviceId} | management bearer | `{"pushToken":"new FCM token"}` → 204 |
| DELETE /v1/devices/{deviceId} | management bearer | revoke device and all subscriptions → 204 |
| POST /v1/devices/{deviceId}/subscriptions | management bearer | `{"name":"your label","criticalEvents":[]}` (policy optional) → 201 `{"subscriptionId":"…","deliveryToken":"…","webhookUrl":"…","pushUrl":"…"}` |
| GET /v1/devices/{deviceId}/subscriptions/{subscriptionId} | management bearer | `{"status":"active","lastEventAt":"…","criticalEvents":[]}` (timestamp omitted until accepted event) |
| PATCH /v1/devices/{deviceId}/subscriptions/{subscriptionId} | management bearer | `{"criticalEvents":["deployment_failure"]}` → 200 current status and policy; use an empty array to disable |
| POST /v1/devices/{deviceId}/subscriptions/{subscriptionId}/test | management bearer | queue local test → 202 |
| DELETE /v1/devices/{deviceId}/subscriptions/{subscriptionId} | management bearer | revoke subscription → 204 |
| POST /v1/hooks/dokploy/{subscriptionId} | delivery bearer | Dokploy JSON; normalized generic alert → 202 |
| POST /v1/push/{subscriptionId} | delivery bearer | `{"title":"Deployment failed","body":"Open DployGo","eventId":"optional stable identifier","type":"build","status":"error","alertType":""}` → 202 |

Configure the Dokploy Webhook notification provider with the generated webhookUrl, and the custom header `Authorization: Bearer <deliveryToken>`. The native JSON adapter includes bounded application and project names for deployments, database/volume names for backups, and server names for threshold alerts. It intentionally discards raw messages, error logs, domains and URLs. Names may be visible on a device lock screen; use a private filtering proxy if those names are sensitive. A timestamp and the event identity fields (including project and application type), or an explicit event identifier, are hashed for retry deduplication (24 hours). Generic push is for private proxies that filter and provide a concise safe message. Never send secrets in title/body: operating systems may display notification content on a lock screen. FCM data contains only the scoped subscription ID, type/status, alertType when present, critical flag, and optionally a hashed event ID. The app maps subscription ID to the local instance; there are no caller-controlled navigation URLs.

Example custom proxy request (placeholder tokens only):

```sh
curl -X POST "$PUSH_URL" \
  -H "Authorization: Bearer $DELIVERY_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"title":"Build failed","body":"Check local instance","type":"build","status":"error","eventId":"deployment-123:error"}'
```

### High-priority notifications

Every subscription defaults to ordinary notification delivery. To opt in for selected alert classes, set the exact policy keys in `criticalEvents` at subscription creation, or update with the management token:

- `deployment_failure`: type=build, status=error or failed.
- `database_backup_failure`: type=database-backup, status=error or failed.
- `volume_backup_failure`: type=volume-backup, status=error or failed.
- `dokploy_backup_failure`: type=dokploy-backup, status=error or failed.
- `server_cpu_threshold` and `server_memory_threshold`: type=CPU or Memory, status=alert, alertType=server-threshold.

For compatibility with Dokploy v0.32.0, native database/volume backup payloads actually use `type=error` or `success` and a matching status. The adapter distinguishes them with databaseType/databaseName versus volumeName/serviceType, rejecting mixed shapes for urgency. The generic push API accepts the normalized types above. Sender titles, bodies, priority and critical flags cannot grant urgency. Unknown and successful notifications stay ordinary. Existing subscriptions and queued jobs have ordinary defaults. A user can revoke their opt-in without revoking the delivery credential. Queued critical deliveries are checked against the current policy again and cannot be escalated retroactively. A per-device cap of ten admitted urgent events/hour downgrades additional events to ordinary, without dropping them. Due urgent work precedes ordinary work; scheduled retries honor their due times. Older than one hour work is dropped after outages.

FCM sends a string `critical` flag in data. Urgent Android delivery uses high transport priority and channel `dploygo_critical`, which must be created with suitable importance in the app. iOS defaults to Time Sensitive. Only Apple-approved builds with user authorization should send `appleCritical: true` on authenticated device token refresh. Omission clears this permission. Eligible events then use the critical interruption level and critical sound. OS settings and delivery throttling may affect presentation.

A 202 means durably queued, **not confirmed delivered**. A worker retries transient failures (up to five attempts, exponential delay; queued jobs expire after one hour). FCM UNREGISTERED pauses delivery and drops pending messages for that token. Webhooks return 503 until the app refreshes the device token. Pairings and critical policies survive. Explicit revocation still deletes them. Duplicate queued events return 202 status duplicate. Revoke a subscription by deleting it and creating another; this is also credential rotation. In-flight FCM requests may still finish after revocation. Registration of a duplicate token rejects with 409; use the existing management token, or an admin must revoke the orphaned registration before re-enrollment.

## Security and operations

- Device management and per-subscription delivery credentials are 256-bit random tokens stored only as SHA-256 digests. FCM targets and pending notification payloads are AES-256-GCM encrypted, with record IDs as associated data; device uniqueness uses a keyed digest. No Dokploy API keys, raw event logs, service credentials or token plaintext in admin or application logs. Subscription labels/IDs and timestamps remain stored; use generic labels. Keep ingress logs free of sensitive headers and bodies.
- File-store durability uses atomic replacement and fsync. Run **only one process/replica** per state volume; state is cached in memory and each mutation rewrites bounded data. Use encrypted volume backups together with independently secured encryption key. This is a small-service design, not suitable for high-throughput or horizontally scaled use. For larger loads replace with transactional DB/outbox.
- Public registration is capped (100/hour global, 30/hour per observed peer IP); API 1200/minute global, 600/minute per peer, management 120/minute per device, delivery 60/hour per subscription. The in-memory counters reset on restart. The reverse proxy is the observed peer; deploy trusted edge/per-client limits before public use, enforce TCP/HTTP body/connection quotas, and protect the origin. Do not trust spoofable client-forwarded IPs. Optional enrollment limits access to trusted deployments; open registration is intentionally account-free but no app attestation is implemented yet. Do not expose unlimited production registration without additional abuse controls or app attestation. Rate limits and capacity are not a guarantee against cloud cost.
- Queued jobs cap at 10,000, subscriptions per device at 20, and dedup keys at 100,000. FCM delivery and state persistence are not one distributed transaction, so an unexpected crash after delivery may produce a duplicate on restart. No live FCM network or real OIDC identity has been exercised in automated tests. Test with your intended device and IdP after deployment.
- Keep FCM/APNs credentials exclusively on the gateway; if the user deploys a private relay, the relay should receive only the scoped delivery token/pushUrl. API clients own and refresh their FCM registration token. No Firebase Auth or Firestore needed.
