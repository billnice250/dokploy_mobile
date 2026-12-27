#!/bin/sh
# Build-time settings are public application configuration, not service keys.
# Intentionally accept an unset Firebase configuration: push stays disabled,
# while the rest of DployGo (including polling) remains usable.
set -eu
flutter_bin=${FLUTTER:-flutter}
if [ "${1:-}" = --local ]; then
  case "${2:-}" in
    android|ios) env_file=".env.$2" ;;
    *) echo "Expected --local android or --local ios" >&2; exit 2 ;;
  esac
  shift 2
  cd "$(dirname "$0")/.."
  [ -r "$env_file" ] || { echo "Missing $env_file" >&2; exit 1; }
  if [ -z "${FLUTTER:-}" ] && [ -x .fvm/flutter_sdk/bin/flutter ]; then
    flutter_bin=.fvm/flutter_sdk/bin/flutter
  fi
  exec "$flutter_bin" "$@" "--dart-define-from-file=$env_file"
fi

if [ "${DPLOYGO_APNS_CRITICAL_ALERTS:-false}" = true ]; then
  set -- "$@" "--dart-define=DPLOYGO_APNS_CRITICAL_ALERTS=true"
fi
if [ -n "${DPLOYGO_GATEWAY_URL:-}" ]; then
  set -- "$@" "--dart-define=DPLOYGO_GATEWAY_URL=$DPLOYGO_GATEWAY_URL"
fi
for key in PROJECT_ID MESSAGING_SENDER_ID API_KEY APP_ID; do
  case "$key" in
    PROJECT_ID) value=${DPLOYGO_FIREBASE_PROJECT_ID:-} ;;
    MESSAGING_SENDER_ID) value=${DPLOYGO_FIREBASE_MESSAGING_SENDER_ID:-} ;;
    API_KEY) value=${DPLOYGO_FIREBASE_API_KEY:-} ;;
    APP_ID) value=${DPLOYGO_FIREBASE_APP_ID:-} ;;
  esac
  if [ -n "$value" ]; then
    set -- "$@" "--dart-define=DPLOYGO_FIREBASE_${key}=$value"
  fi
done
exec "$flutter_bin" "$@"
