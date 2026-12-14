#!/usr/bin/env bash
# Run the unmodified, pinned guard outside the app tree. No hooks installed.
set -euo pipefail
revision=ad37ccff08d6aeb3d0eb7eeb8ab4e8145412eade
root=$(cd "$(dirname "$0")/.." && pwd)
if [[ -n ${STORE_PLAYBOOK:-} ]]; then
  playbook=$STORE_PLAYBOOK
else
  playbook=$(mktemp -d "${TMPDIR:-/tmp}/ncloud-guard.XXXXXXXX")
  trap 'rm -rf "$playbook"' EXIT
  git init -q "$playbook"
  git -C "$playbook" fetch -q --depth=1 https://github.com/mjmirza/app-store-compliance.git "$revision"
  git -C "$playbook" checkout -q --detach FETCH_HEAD
fi
[[ $(git -C "$playbook" rev-parse HEAD) == "$revision" ]] || exit 1
if [[ $# == 0 ]]; then
  bash "$playbook/agent-os/hooks/app-store-compliance-guard.sh" "$root"
else
  app=$1
  test -f "$app/PrivacyInfo.xcprivacy"
  find "$app" -name PrivacyInfo.xcprivacy -print0 | xargs -0 python3 "$playbook/scripts/validate-privacy-manifest.py"
  echo "Validated all privacy manifests in $app"
fi
