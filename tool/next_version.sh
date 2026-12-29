#!/usr/bin/env bash
# Prints the version after the latest vX.Y.Z tag. Preview tags are ignored.
set -euo pipefail
cd "$(dirname "$0")/.."
bump=${1:-patch}
# 1.0.0 went to App Store Connect before releases were tagged.
last=$( { echo v1.0.0; git tag --list 'v*'; } |
  sed -nE 's/^v([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)
IFS=. read -r major minor patch <<< "$last"
case "$bump" in
  major) echo "$((major + 1)).0.0" ;;
  minor) echo "$major.$((minor + 1)).0" ;;
  patch) echo "$major.$minor.$((patch + 1))" ;;
  *) echo 'Usage: bash tool/next_version.sh [patch|minor|major]' >&2; exit 2 ;;
esac
