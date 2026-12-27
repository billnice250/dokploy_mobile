# Android standalone preview

The [Android standalone APK workflow](https://github.com/billnice250/dokploy_mobile/actions/workflows/android_apk.yml)
builds a release-mode APK (not a Play App Bundle). It does not use Google Play
credentials, upload to Play, or modify the store application.

## Install

1. Look for an `android-preview-*` prerelease under
   [GitHub Releases](https://github.com/billnice250/dokploy_mobile/releases).
   Download `DployGo-Preview.apk` and its SHA-256 checksum. If no such release
   exists, use a CI artifact or request access to the
   [Google Play closed beta](https://github.com/billnice250/dokploy_mobile/issues/12).
2. Check the SHA-256 checksum against the accompanying file (e.g.
   `sha256sum -c DployGo-Preview.apk.sha256`).
3. Open the APK on Android 7.0 or later, grant install permission to the
   file-opening app if prompted, then revoke that permission after installation.
4. Open DployGo Preview. A clean install starts in Demo Infrastructure.

Preview builds use `it.billnice.apps.dokploy.preview` and a dedicated signing
key, so they can coexist with the Play app. Existing sideloaded previews signed
with a different key must be uninstalled before installation (that removes
their saved data); future upgrades require the same preview signing key.
CI validates the signature and package identity, not physical-device behavior.

Only opting in to the Google Play closed track counts towards the Play
testing requirement. Sideloading is independent.

## Generate a preview

Pull requests changing Android or app code automatically create a disposable
CI-signed APK with the separate package ID `it.billnice.apps.dokploy.preview.ci`.
Download and unzip the **dploygo-android-preview** artifact from the workflow run
(GitHub sign-in is required). This is useful for review only; its key is
regenerated for every run, so uninstall the CI version before installing another.

For persistent previews, configure a dedicated PKCS#12 keystore (do not reuse
the Play upload key). Keep a secure offline backup of the key and passwords.
Repository Actions secrets:

- `PREVIEW_KEYSTORE_BASE64`
- `PREVIEW_KEYSTORE_PASSWORD`
- `PREVIEW_KEY_ALIAS`
- `PREVIEW_KEY_PASSWORD` (optional if equal to the store password)

For example, the following creates a separate key on your own machine and
sets the corresponding GitHub secrets using an authenticated GitHub CLI.
Use an existing preview key instead if already available.

```bash
umask 077
keytool -genkeypair -storetype PKCS12 -keystore preview.p12 \
  -alias preview -keyalg RSA -keysize 3072 -validity 10000
base64 < preview.p12 | tr -d '\n' | gh secret set PREVIEW_KEYSTORE_BASE64
gh secret set PREVIEW_KEYSTORE_PASSWORD
gh secret set PREVIEW_KEY_ALIAS --body preview
```

Never commit the keystore or passwords. The workflow fails if its dedicated
key is missing; it never falls back to the store key.

Once the workflow is on main, open Actions → Android standalone APK →
Run workflow on main. The default generates the signed artifact only.
Select **publish** to create a public prerelease tagged `android-preview-*`
with the APK and checksum. That tag is excluded from the Play workflow; do not
publish preview assets through a normal store release tag. The existing Play
pipeline remains independent.
