# Android APK releases

## Play-signed APK (recommended)

The [Android Play-signed APK release workflow](https://github.com/billnice250/dokploy_mobile/actions/workflows/android_play_apk.yml)
runs after successful main-branch Play uploads. It calls Google's
[Generated APKs API](https://developers.google.com/android-publisher/download-apks)
to retrieve the universal APK for the exact uploaded versionCode. No new
Play upload or rollout is performed by this workflow; a committed draft
bundle is sufficient. It checks the signature against the Play-generated
certificate, package `it.billnice.apps.dokploy`, versionName and versionCode,
and publishes `DployGo.apk` plus `DployGo.apk.sha256` in a GitHub-only
prerelease tagged `android-preview-play-<versionCode>`.
The old separate-package preview remains available; it cannot be upgraded
in place to the Play package.

To backfill an already uploaded build, run **Android Play-signed APK release**
on main with the exact uploaded versionCode and corresponding source SHA.
For 1.4.0/build 55, use `55` and
`17e54450b73bf4858edf374caaaa0075e3e7dfde`.
This requires the existing GCP WIF variables and service account access to
Generated APKs. If Play returns multiple app signing certificates, set
the public fingerprint variable `PLAY_APP_SIGNING_SHA256` to the intended
Play **app signing** certificate (not the upload certificate).

If automatic protection is reported and the API does not explicitly identify
the universal file as unprotected, the workflow stops rather than publishing
a potentially installer-locked file. Use Google's documented
[external-distribution download option](https://support.google.com/googleplay/android-developer/answer/10183279)
or prepare an appropriate unprotected test-track build. No Play protection
settings are changed automatically.

A matching package/signing certificate and non-decreasing versionCode allow
Android to retain app data when updating. Physical-device behavior and push
configuration are not established by APK verification. GitHub installations
do not count toward Play closed-testing requirements.

## Separate-package standalone preview (legacy)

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
