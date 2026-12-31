#!/bin/bash
# Called from build.sh to build and bundle disklens-peer.
set -euo pipefail
cd "$(dirname "$0")/.."
app=$1
arch=$2
case "$arch" in
  arm64) cpu=arm64 ;;
  x86_64) cpu=amd64 ;;
  *) echo "Unsupported peer helper architecture $arch" >&2; exit 1 ;;
esac
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin"
helper="build/peer/darwin-$cpu/disklens-peer"
if [[ -n "${DISKLENS_PEER_HELPER:-}" ]]; then
  helper="$DISKLENS_PEER_HELPER"
elif command -v go >/dev/null; then
  mkdir -p "$(dirname "$helper")"
  (cd Peer && GOOS=darwin GOARCH="$cpu" CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o "../$helper" .)
elif [[ ! -x "$helper" ]]; then
  echo 'No Go compiler or prebuilt peer helper. Building without tailnet peer sync.' >&2
  exit 0
fi
mkdir -p "$app/Contents/MacOS"
install -m 755 "$helper" "$app/Contents/MacOS/disklens-peer"
codesign --force --sign - "$app/Contents/MacOS/disklens-peer"
