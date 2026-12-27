# Optional reliable push notifications

DployGo normally connects directly to your Dokploy instances and polls for
local notification events. Once push is configured for an instance, polling
updates its deployment baseline without generating local alerts or history
entries. For manual webhooks, confirm setup in the app after testing delivery.
Disconnecting push restores local alerts if enabled. A gateway outage alone
does not switch delivery modes.
The app remains usable when push is not configured, notification permission
is denied, or the gateway is unreachable. The gateway is not required for
normal server management.

## Architecture

The Go service in [`notification-gateway/`](../notification-gateway/) is a
self-contained binary with an embedded OIDC-protected operator dashboard.
The configured default **base URL** is `https://notify-dploygo.billnice.it`.
It exposes both the Dokploy webhook adapter and a generic push interface.

```text
Default: Dokploy ── HTTPS webhook ──> DployGo gateway ──> FCM ──> phone
Private: Dokploy ──> your own proxy ── HTTPS push API ──> gateway ──> FCM ──> phone
```

A private proxy can filter, redact or replace the original event before it
reaches the gateway. The gateway must not learn Dokploy API keys, client
certificates, management URLs or raw logs. Firebase server credentials belong
only to the gateway. Official mobile builds are tied to the configured Firebase
project; a wholly independent gateway can be used with a separately configured
client build and push credentials.

## Build and configure the mobile app

Create a Firebase project and register the published iOS and Android application
IDs. Register `it.billnice.apps.dokploy.preview` separately if you want push in
standalone previews. The disposable CI package must not use production settings.
Enable Push Notifications with the correct iOS provisioning profile and configure
APNs in Firebase before distributing push-enabled iOS builds. None of the
Firebase Admin credential files, APNs signing keys, or device/relay access tokens
belongs in the mobile application or source repository.

Client Firebase options are public application configuration, **not server keys**.
### Local builds

Keep the five client settings listed below in ignored root files `.env.android`
and `.env.ios` as plain `KEY=value` lines without `export`. Use the matching
platform API key and app ID. Everything in these files becomes a Dart define.
Keep server credentials and signing settings out of both files.

Run `make android` (release APK), `make appbundle` (Play), or `make ios`
(release IPA). For development use `make run-android DEVICE=emulator-5554`
or `make run-ios DEVICE=<device-id>` with an ID from Flutter devices.
These targets use `sh scripts/flutter_build_with_push.sh --local android`
or `--local ios` followed by Flutter arguments. They prefer the project FVM
SDK and accept `FLUTTER=/path/to/flutter`. Configure local APNs in Xcode.

### Environment-based builds

Use `scripts/flutter_build_with_push.sh` for both platforms. It forwards these
environment values as Dart defines:

```sh
export DPLOYGO_GATEWAY_URL=https://notify-dploygo.billnice.it
export DPLOYGO_FIREBASE_PROJECT_ID=your-project-id
export DPLOYGO_FIREBASE_MESSAGING_SENDER_ID=your-sender-id
export DPLOYGO_FIREBASE_API_KEY=your-public-client-api-key
export DPLOYGO_FIREBASE_APP_ID=your-platform-app-id
sh scripts/flutter_build_with_push.sh build apk --release
# For iOS substitute: build ipa --release
```

The gateway defaults to the URL above when `DPLOYGO_GATEWAY_URL` is unset.
The existing GitHub Play release and standalone publishing workflows are left
unchanged until the repository owner configures their per-package Firebase
client options and chooses to enable push in those release builds. The wrapper
above can be used to pass the same settings for each distribution channel;
use a distinct Firebase Android application configuration for Preview. Xcode
Cloud reads `DPLOYGO_FIREBASE_*` in the workflow environment
and passes them into its Flutter generated configuration. After enabling Push
Notifications on the app identifier and provisioning profile and registering
the APNs key in Firebase, set `DPLOYGO_APNS_ENVIRONMENT=production` in the
Xcode Cloud distribution workflow. Its post-clone script adds the app-only
APS entitlement for that build; local development can enable the capability in
Xcode (using the appropriate APNs environment). Unset leaves the existing
app and widget entitlements intact. An unset Firebase
configuration is supported and must not break ordinary builds.

## Set up a webhook

In the mobile app, select the desired Dokploy instance, go to Notifications,
and enable reliable push. Grant system notification permission only if desired.
DployGo registers the device with the gateway, creates a per-instance delivery
credential and prepares a webhook. The app can attempt installation through
Dokploy's `notification.createCustom` API on compatible servers; if the API key
lacks permission, copy the endpoint and bearer header into Dokploy Notifications
→ Webhook. Choose events there and send a test notification. Do not copy tokens
into tickets or screenshots.

For advanced setup, configure Dokploy to send its webhook to your private HTTPS
proxy endpoint (for example `https://relay.example.org/dokploy`). That endpoint
can call the gateway's generic push API after applying local policy. Use only a
proxy-scoped delivery credential; a device management credential must never go
to the proxy or to Dokploy. Configure authentication **for your private proxy**
separately from the gateway delivery credential.

Example generic delivery request (placeholders, not real secrets):

```sh
curl --fail-with-body --request POST \
  'https://notify-dploygo.billnice.it/v1/push/SUBSCRIPTION_ID' \
  --header 'Authorization: Bearer DELIVERY_TOKEN' \
  --header 'Content-Type: application/json' \
  --data '{"title":"Deployment failed","body":"Open DployGo for details","type":"build","status":"error","eventId":"your-unique-event-id"}'
```

No network callback to the Dokploy instance is made by the gateway. Avoid
passing infrastructure details in generic messages. For the built-in adapter,
Dokploy may send sensitive fields including domains, build links, names and
error messages as part of the webhook. Use the private proxy if those fields
must never leave your network. Only selected, minimal notification fields should
be delivered onward. The mobile app retrieves actual details from the active,
locally configured instance.

## Critical notification rules

In the app, select which failure classes need immediate attention. The default
is no critical rules. Rules are stored on each gateway subscription, separately
for each local Dokploy instance, and are changed only using the device's
management credential. An ordinary delivery token cannot set its own urgency.
The gateway checks the event type and status, so a successful backup and a
routine deployment are never promoted to critical merely because their titles
look urgent. The supported classes are failed deployment, failed database backup,
failed volume backup, failed control-plane backup, CPU threshold, and memory
threshold. The corresponding events must be enabled in the Dokploy webhook.

Critical-classified pushes use the dedicated Android high-importance notification
channel and iOS Time Sensitive interruption level. Enable the Time Sensitive
Notifications capability and appropriate app provisioning in Xcode; for Xcode
Cloud set `DPLOYGO_APNS_TIME_SENSITIVE=true` alongside the APNs environment.

### Apple Critical Alerts (optional)

Deploy the updated gateway first. Request Apple approval for the Runner App ID
and refresh its signing profiles before setting `DPLOYGO_APNS_CRITICAL_ALERTS=true`
in Xcode Cloud. Leave it unset for ordinary builds. For local builds enable the
Critical Alerts capability on Runner in Xcode and add the same flag to `.env.ios`.

After pairing, tap **Allow or check Apple Critical Alerts** and grant the iOS
permission. Select urgent event categories for each instance. Only those
events can sound through mute or Focus. Change permission in iOS Settings →
Notifications → DployGo. The app syncs on startup, resume after a permission
change, and token refresh. If offline, reopen the app when connected to sync.
Time Sensitive remains the fallback when permission is off.
Do not use these notifications as a sole safety-critical monitoring channel.

## HTTP contract

All paths are relative to the gateway base URL. Device management and per-
subscription delivery credentials are distinct and independently revocable.
Management requests use the device's bearer credential. A sender uses the
particular subscription's delivery bearer only.

| Method | Path | Purpose |
|---|---|---|
| POST | `/v1/devices/register` | Register `{pushToken,platform}`; return `deviceId,managementToken` |
| PATCH | `/v1/devices/{deviceId}` | Update `pushToken` and optional `appleCritical` (defaults to false) |
| DELETE | `/v1/devices/{deviceId}` | Revoke device and subscriptions |
| POST | `/v1/devices/{deviceId}/subscriptions` | Create `{name,criticalEvents?}`; return `subscriptionId,deliveryToken,webhookUrl,pushUrl` |
| GET | `/v1/devices/{deviceId}/subscriptions/{subscriptionId}` | Status, optional last-event timestamp and `criticalEvents` |
| PATCH | `/v1/devices/{deviceId}/subscriptions/{subscriptionId}` | Update `{criticalEvents:[...]}`; empty list disables urgency |
| DELETE | `/v1/devices/{deviceId}/subscriptions/{subscriptionId}` | Revoke sender and webhook |
| POST | `/v1/devices/{deviceId}/subscriptions/{subscriptionId}/test` | Send a test alert |
| POST | `/v1/hooks/dokploy/{subscriptionId}` | Accept Dokploy JSON with scoped delivery bearer |
| POST | `/v1/push/{subscriptionId}` | Accept normalized push with scoped delivery bearer |

## Operations and testing

See the [gateway README](../notification-gateway/README.md) for deployment,
OIDC setup, registration policy, storage, and monitoring. The operator dashboard
is protected separately by OIDC. It is not a consumer sign-in or a public view
of registered devices. Configure appropriate device visibility for operators;
credentials should never be displayed.

Both mobile and backend should be tested independently. The repository's Go
workflow runs tests and builds the binary, and Android CI exercises the app
without Firebase configuration. The iOS compile-check workflow also compiles
without signing or Firebase configuration, using Swift Package Manager only.
The repository no longer needs a Podfile; CI explicitly rejects CocoaPods
fallback. Use Xcode 26.2 or newer, as required by Firebase Swift packages. Before enabling production push, verify an
actual authenticated Dokploy event, token rotation, revoke, a lost gateway
connection, private proxy behavior, foreground/background delivery on physical
Android and iPhone, and iOS archive signing. Publish the updated privacy notice
and evaluate current App Store and Play privacy disclosures before rollout.
