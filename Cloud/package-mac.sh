#!/bin/bash
# Called from both build.sh and the Xcode app target.
set -euo pipefail
cd "$(dirname "$0")/.."
app=$1
arch=$2
case "$arch" in
  arm64) cpu=arm64 ;;
  x86_64) cpu=amd64 ;;
  *) echo "Unsupported cloud helper architecture $arch" >&2; exit 1 ;;
esac
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin"
helper="build/cloud/darwin-$cpu/disklens-cloud"
if [[ -n "${DISKLENS_CLOUD_HELPER:-}" ]]; then
  helper="$DISKLENS_CLOUD_HELPER"
elif command -v go >/dev/null; then
  mkdir -p "$(dirname "$helper")"
  (cd Cloud && GOOS=darwin GOARCH="$cpu" CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o "../$helper" .)
elif [[ ! -x "$helper" ]]; then
  echo 'No Go compiler or prebuilt cloud connector. Building with synced folders and existing remotes only.' >&2
  exit 0
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$helper" "$app/Contents/MacOS/disklens-cloud"
cp Cloud/NOTICES.txt "$app/Contents/Resources/Cloud-NOTICES.txt"
codesign --force --sign - "$app/Contents/MacOS/disklens-cloud"
