#!/usr/bin/env bash
# Signed store artifacts only. Preview APK builds use a separate CI signer.
set -euo pipefail
cd "$(dirname "$0")/.."
usage='Usage: bash tool/build_store.sh android|ios BUILD_NUMBER [VERSION]'
case "${2:-}" in
  ''|0*|*[!0-9]*) echo "$usage" >&2; exit 2 ;;
esac
version=${3:-$(sed -n 's/^version: *\([0-9.]*\).*/\1/p' pubspec.yaml)}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "$usage" >&2; exit 2; }
case "$1" in
  android)
    : "${NCLOUD_UPLOAD_KEYSTORE:?Set the absolute path to the upload keystore}"
    : "${NCLOUD_STORE_PASSWORD:?Set the upload store password}"
    : "${NCLOUD_UPLOAD_ALIAS:?Set the upload alias}"
    : "${NCLOUD_KEY_PASSWORD:?Set the upload key password}"
    [[ "$NCLOUD_UPLOAD_KEYSTORE" = /* && -f "$NCLOUD_UPLOAD_KEYSTORE" ]] || {
      echo 'NCLOUD_UPLOAD_KEYSTORE must be an absolute path to an existing file' >&2; exit 2; }
    flutter build appbundle --release --build-name="$version" --build-number="$2"
    ;;
  ios)
    : "${APPLE_TEAM_ID:?Set the 10-character Apple Developer team ID}"
    : "${ASC_KEY_ID:?Set the App Store Connect API key ID}"
    : "${ASC_ISSUER_ID:?Set the App Store Connect API issuer ID}"
    : "${ASC_KEY_PATH:?Set the absolute path to the AuthKey .p8 file}"
    [[ "$ASC_KEY_PATH" = /* && -f "$ASC_KEY_PATH" ]] || {
      echo 'ASC_KEY_PATH must be an absolute path to an existing file' >&2; exit 2; }
    archive=$PWD/build/ios/archive/Runner.xcarchive
    rm -rf "$archive" build/ios/ipa
    flutter build ios --release --config-only --no-codesign \
      --build-name="$version" --build-number="$2"
    (cd ios && pod install --deployment)
    # Archive unsigned: signing here would create a new development certificate
    # on every clean CI machine. The export signs with Apple's cloud-managed
    # distribution certificate instead.
    xcodebuild archive -quiet -workspace ios/Runner.xcworkspace -scheme Runner \
      -configuration Release -destination 'generic/platform=iOS' \
      -archivePath "$archive" CODE_SIGNING_ALLOWED=NO
    if [[ -n ${NCLOUD_ARCHIVE_ONLY:-} ]]; then echo "Unsigned archive: $archive"; exit 0; fi
    options=$PWD/build/ios/ExportOptions.plist
    rm -f "$options"
    plutil -create xml1 "$options"
    plutil -insert method -string app-store-connect "$options"
    plutil -insert destination -string export "$options"
    plutil -insert signingStyle -string automatic "$options"
    plutil -insert teamID -string "$APPLE_TEAM_ID" "$options"
    plutil -insert manageAppVersionAndBuildNumber -bool NO "$options"
    xcodebuild -exportArchive -archivePath "$archive" -exportPath build/ios/ipa \
      -exportOptionsPlist "$options" -allowProvisioningUpdates \
      -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" \
      -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    mv build/ios/ipa/*.ipa build/ios/ipa/ncloud.ipa
    # Check what will really ship, not the unsigned archive.
    signed=$(mktemp -d "${TMPDIR:-/tmp}/ncloud-ipa.XXXXXXXX")
    trap 'rm -rf "$signed"' EXIT
    unzip -q build/ios/ipa/ncloud.ipa -d "$signed"
    app=$signed/Payload/Runner.app
    codesign --verify --deep --strict "$app"
    codesign -d --entitlements - --xml "$app" > "$signed/entitlements.plist"
    # Keychain storage fails at run time without the application identifier.
    identifier=$(/usr/libexec/PlistBuddy -c 'Print :application-identifier' "$signed/entitlements.plist")
    [[ $identifier == *.app.ncloud.ncloud ]] || {
      echo "Unexpected application identifier: $identifier" >&2; exit 1; }
    bash tool/check_stores.sh "$app"
    ;;
  *) echo 'Choose android or ios.' >&2; exit 2 ;;
esac
