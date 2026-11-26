#!/bin/bash
# Add a Bosch/Siemens dishwasher: sign the relay in to Home Connect. No sudo, no restart.
#   deploy/homeconnect-login.sh <client id>      first time
#   deploy/homeconnect-login.sh                  sign in again with the saved client id
#   deploy/homeconnect-login.sh <client id> --secret   if sign-in asks for the client secret
# The client id comes from an application you register at developer.home-connect.com
# (OAuth flow: Device Flow). Your browser opens; approve there with the account your
# Home Connect app uses. The tokens go to $DATA_DIR/homeconnect.json (mode 600).
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$0")/lib.sh"

[[ $EUID -ne 0 ]] || die "run without sudo"
[[ -x "$BIN" ]] || die "$BIN missing; run deploy/build.sh first"
relay_env
args=()
if [[ $# -gt 0 && "$1" != --* ]]; then args+=(--client-id "$1"); shift; fi
"$BIN" homeconnect-login "${args[@]}" "$@"
