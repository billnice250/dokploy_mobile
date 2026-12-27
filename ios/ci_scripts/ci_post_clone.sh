#!/bin/sh
set -e

############################
# 1. MOVE TO PROJECT ROOT  #
############################
cd "$CI_PRIMARY_REPOSITORY_PATH/"

echo "Current directory:"
pwd

###################################
# 2. INSTALL FLUTTER FROM GITHUB  #
###################################
git clone https://github.com/flutter/flutter.git --depth 1 -b 3.44.1 "$HOME/flutter"

##########################################
# 3. MAKE SURE CI USES *THIS* FLUTTER    #
##########################################
export FLUTTER_ROOT="$HOME/flutter"
export PATH="$FLUTTER_ROOT/bin:$PATH"

echo "Using Flutter from:"
which flutter
flutter --version
flutter config --enable-swift-package-manager
sh scripts/check_ios_swiftpm.sh source
# Refuse an accidental CocoaPods fallback while building native packages.
NO_PODS_DIR=$(mktemp -d)
trap 'rm -rf "$NO_PODS_DIR"' EXIT
printf '#!/bin/sh\necho "CocoaPods is disabled for this build" >&2\nexit 1\n' > "$NO_PODS_DIR/pod"
chmod +x "$NO_PODS_DIR/pod"
export PATH="$NO_PODS_DIR:$PATH"

########################################
# 4. CREATE REQUIRED PRIVATE ASSET FILE #
########################################
# .env is intentionally gitignored, but pubspec.yaml declares it as a Flutter
# asset. Flutter's release asset bundler requires the file to exist even when
# runtime code treats dotenv loading as optional.
if [ ! -f .env ]; then
  {
    if [ -n "${GOOGLE_SERVER_CLIENT_ID:-}" ]; then
      printf 'GOOGLE_SERVER_CLIENT_ID=%s\n' "$GOOGLE_SERVER_CLIENT_ID"
    else
      printf '# Created by Xcode Cloud for Flutter asset bundling.\n'
    fi
  } > .env
fi

##################################
# 5. GENERATE iOS ENGINE ARTIFACTS
##################################
flutter precache --ios

#############################################
# 6. CLEAN + GET PUB DEPENDENCIES
#############################################
flutter clean
flutter pub get

########################################################
# 7. **CRITICAL STEP**: GENERATE FLUTTER IOS ARTIFACTS #
########################################################
# This is REQUIRED or your build will fail:
# - missing Flutter.xcframework
# - Google Fonts missing
# - missing flutter_assets
# - Xcode archive fails
#
# Flutter writes FLUTTER_BUILD_NUMBER into Generated.xcconfig. Use Xcode
# Cloud's monotonically increasing build number instead of reusing the static
# `+1` from pubspec.yaml, which App Store Connect rejects after the first
# upload of a marketing version.
if [ -n "${CI_BUILD_NUMBER:-}" ]; then
  echo "Using Xcode Cloud build number: $CI_BUILD_NUMBER"
  sh scripts/flutter_build_with_push.sh build ios --release --no-codesign \
    --build-number="$CI_BUILD_NUMBER"
else
  echo "CI_BUILD_NUMBER is unavailable; using the pubspec build number."
  sh scripts/flutter_build_with_push.sh build ios --release --no-codesign
fi

# Opt-in only: Xcode Cloud's provisioning profile must already have the
# Push Notifications capability enabled. Leave existing widget/app entitlements
# untouched for builds without configured push signing.
if [ -n "${DPLOYGO_APNS_ENVIRONMENT:-}" ]; then
  case "$DPLOYGO_APNS_ENVIRONMENT" in
    development|production) ;;
    *) echo "DPLOYGO_APNS_ENVIRONMENT must be development or production" >&2; exit 1 ;;
  esac
  /usr/libexec/PlistBuddy -c "Set :aps-environment $DPLOYGO_APNS_ENVIRONMENT" ios/Runner/Runner.entitlements 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :aps-environment string $DPLOYGO_APNS_ENVIRONMENT" ios/Runner/Runner.entitlements
fi

# Time Sensitive is separate from Apple's restricted Critical Alerts.
# Enable only after the app's capability and distribution provisioning are ready.
if [ "${DPLOYGO_APNS_TIME_SENSITIVE:-false}" = true ]; then
  if [ -z "${DPLOYGO_APNS_ENVIRONMENT:-}" ]; then
    echo "DPLOYGO_APNS_TIME_SENSITIVE requires APNs signing configuration" >&2
    exit 1
  fi
  /usr/libexec/PlistBuddy -c "Set :com.apple.developer.usernotifications.time-sensitive true" ios/Runner/Runner.entitlements 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :com.apple.developer.usernotifications.time-sensitive bool true" ios/Runner/Runner.entitlements
fi

# Only for Runner profiles approved by Apple for Critical Alerts.
if [ "${DPLOYGO_APNS_CRITICAL_ALERTS:-false}" = true ]; then
  if [ -z "${DPLOYGO_APNS_ENVIRONMENT:-}" ]; then
    echo "Critical Alerts require DPLOYGO_APNS_ENVIRONMENT" >&2
    exit 1
  fi
  key=com.apple.developer.usernotifications.critical-alerts
  /usr/libexec/PlistBuddy -c "Set :$key true" ios/Runner/Runner.entitlements 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :$key bool true" ios/Runner/Runner.entitlements
fi

sh scripts/check_ios_swiftpm.sh compiled
echo "Flutter iOS build artifacts generated."

#############################################
# 8. DONE — XCODE ARCHIVE WILL NOW WORK
#############################################
ls -R $FLUTTER_ROOT/bin/cache/artifacts/engine/ios
ls -R build/ios/Release-iphoneos/

exit 0
