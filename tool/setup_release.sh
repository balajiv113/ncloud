#!/usr/bin/env bash
# Run once per platform on your own computer. Stores release credentials as
# encrypted secrets in the "store-release" GitHub environment.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
secret() { gh secret set "$1" --repo "$repo" --env store-release; }
expand() { printf '%s' "${1/#\~/$HOME}"; }

environment() {
  # Only main and version tags may read these secrets.
  gh api -X PUT "repos/$repo/environments/store-release" --input - >/dev/null \
    <<< '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
  local policies="repos/$repo/environments/store-release/deployment-branch-policies" existing
  existing=$(gh api "$policies" --jq '.branch_policies[].name')
  grep -qx main <<< "$existing" || gh api -X POST "$policies" -f name=main -f type=branch >/dev/null
  grep -qxF 'v*' <<< "$existing" || gh api -X POST "$policies" -f name='v*' -f type=tag >/dev/null
}

case "${1:-}" in
  ios)
    read -r -p 'Path to AuthKey_XXXX.p8: ' key; key=$(expand "$key")
    grep -q 'BEGIN PRIVATE KEY' "$key" || { echo 'Not a .p8 private key' >&2; exit 1; }
    read -r -p 'Key ID: ' key_id
    read -r -p 'Issuer ID: ' issuer
    read -r -p 'Team ID (10 characters): ' team
    [[ $key_id =~ ^[A-Z0-9]+$ && $issuer =~ ^[0-9a-fA-F-]{36}$ && $team =~ ^[A-Z0-9]{10}$ ]] || {
      echo 'Key ID, issuer ID or team ID looks wrong' >&2; exit 1; }
    environment
    secret ASC_KEY_P8 < "$key"
    printf '%s' "$key_id" | secret ASC_KEY_ID
    printf '%s' "$issuer" | secret ASC_ISSUER_ID
    printf '%s' "$team" | secret APPLE_TEAM_ID
    ;;
  android)
    # Play accepts only the upload key it already knows, so reuse the existing one.
    default=$HOME/.ncloud/signing/ncloud-upload.p12
    read -r -p "Path to the upload keystore [$default]: " keystore
    keystore=$(expand "${keystore:-$default}")
    read -r -s -p 'Keystore password: ' password; echo
    export password
    listing=$(keytool -list -v -keystore "$keystore" -storepass:env password) || {
      echo 'Could not open the keystore with that password' >&2; exit 1; }
    alias=$(sed -n 's/^Alias name: //p' <<< "$listing")
    [[ -n $alias && $alias != *$'\n'* ]] || { echo 'Expected exactly one key in the keystore' >&2; exit 1; }
    echo 'Compare with Play Console > App integrity > Upload key certificate:'
    grep 'SHA256:' <<< "$listing"
    read -r -p 'Does it match? [y/N] ' answer
    [[ $answer == [yY] ]] || exit 1
    environment
    base64 < "$keystore" | tr -d '\n' | secret ANDROID_KEYSTORE_BASE64
    printf '%s' "$password" | secret ANDROID_KEYSTORE_PASSWORD
    printf '%s' "$alias" | secret ANDROID_KEY_ALIAS
    read -r -p 'Path to Play service account JSON (Enter to add later): ' json; json=$(expand "$json")
    if [[ -n $json ]]; then
      grep -q '"service_account"' "$json" || { echo 'Not a service account key' >&2; exit 1; }
      secret PLAY_SERVICE_ACCOUNT_JSON < "$json"
    fi
    ;;
  *) echo 'Usage: bash tool/setup_release.sh ios|android' >&2; exit 2 ;;
esac
echo "Saved to the store-release environment of $repo."
