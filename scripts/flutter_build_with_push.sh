#!/bin/sh
# Build-time settings are public application configuration, not service keys.
# Intentionally accept an unset Firebase configuration: push stays disabled,
# while the rest of DployGo (including polling) remains usable.
set -eu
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
exec flutter "$@"
