#!/bin/bash
# Pair a phone or a Mac with the relay. No sudo. The key is never printed.
#   deploy/pair.sh          shows the pairing link (washtower://pair?…) as a QR code in
#                           Preview: scan it with the iPhone's camera and WashTower opens it
#   deploy/pair.sh --copy   copies the link instead, for WashTower Widget on a Mac: with
#                           Universal Clipboard, paste it into Settings on the other Mac
#                           within a couple of minutes (Settings › Paste Pairing Link)
# The key is made on first use and then reused, so every device gets the same link.
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$0")/lib.sh"

[[ -x "$BIN" ]] || die "$BIN missing; run deploy/build.sh first"
relay_env
link="$("$BIN" pair --url "https://$PUBLIC_HOSTNAME" 2>/dev/null | grep '^washtower://pair' | tail -1)"
[[ -n "$link" ]] || die "couldn't make a pairing link (try: $BIN pair --url https://$PUBLIC_HOSTNAME)"

if [[ "${1:-}" == "--copy" ]]; then
  printf '%s' "$link" | pbcopy
  say "Copied the pairing link. In WashTower Widget on the other Mac: Settings › Paste Pairing Link"
  exit 0
fi

out="$(mktemp -d)/washtower-pair.png"
swift "$DEPLOY_DIR/qr.swift" "$link" "$out" || die "couldn't draw the QR code"
say "Scan this with the iPhone's camera, then close it: $out"
open -a Preview "$out"
