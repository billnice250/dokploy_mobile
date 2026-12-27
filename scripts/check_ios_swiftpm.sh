#!/bin/sh
# Validate source and generated build output without relying on `pod` existing.
set -eu
fail() { printf '%s\n' "$1" >&2; exit 1; }
for p in ios/Podfile ios/Podfile.lock ios/Pods ios/.symlinks; do
  [ ! -e "$p" ] || fail "CocoaPods fallback or stale artifact detected: $p"
done
if grep -E '\[CP\]|PODS_ROOT|PODS_PODFILE_DIR_PATH|Pods_Runner|Pods-Runner|Pods/Target Support Files' \
    ios/Runner.xcodeproj/project.pbxproj ios/Flutter/*.xcconfig; then
  fail 'CocoaPods build configuration remains in the Xcode project'
fi
case "${1:-source}" in
  source) ;;
  compiled)
    grep -q 'FlutterGeneratedPluginSwiftPackage' ios/Runner.xcodeproj/project.pbxproj || fail 'Flutter Swift package missing from Xcode project'
    grep -q 'Run Prepare Flutter Framework Script' ios/Runner.xcodeproj/xcshareddata/xcschemes/Runner.xcscheme || fail 'Flutter SwiftPM scheme pre-action missing'
    [ -d ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage ] || fail 'Flutter-generated plugin Swift package missing'
    ;;
  *) fail 'Usage: check_ios_swiftpm.sh [source|compiled]' ;;
esac
printf '%s\n' 'SwiftPM dependency checks passed; no CocoaPods integration detected.'
