#!/usr/bin/env bash
# Signed store artifacts only. Preview APK builds use a separate CI signer.
set -eu
cd "$(dirname "$0")/.."
case "${2:-}" in
  ''|0*|*[!0-9]*) echo 'Usage: bash tool/build_store.sh android|ios BUILD_NUMBER' >&2; exit 2 ;;
esac
case "$1" in
  android)
    : "${NCLOUD_UPLOAD_KEYSTORE:?Set the absolute path to the upload keystore}"
    : "${NCLOUD_STORE_PASSWORD:?Set the upload store password}"
    : "${NCLOUD_UPLOAD_ALIAS:?Set the upload alias}"
    : "${NCLOUD_KEY_PASSWORD:?Set the upload key password}"
    [[ "$NCLOUD_UPLOAD_KEYSTORE" = /* && -f "$NCLOUD_UPLOAD_KEYSTORE" ]] || exit 2
    flutter build appbundle --release --build-number="$2"
    ;;
  ios)
    flutter build ipa --release --build-number="$2" --export-method=app-store
    ;;
  *) echo 'Choose android or ios.' >&2; exit 2 ;;
esac
