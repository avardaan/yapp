#!/bin/bash
# Sign website/models.json with the Sparkle Ed25519 key in Keychain (same key as app updates).
# Writes website/models.json.sig (base64) and copies both into Resources/ for bundling.
set -euo pipefail
cd "$(dirname "$0")/.."
TOOLS="$PWD/.build/artifacts/sparkle/Sparkle/bin"
ACCOUNT="${YAPP_SPARKLE_ACCOUNT:-zeroslop.yapp}"
SIG=$("$TOOLS/sign_update" --account "$ACCOUNT" -p website/models.json)
[[ -n "$SIG" ]] || { echo "Signing failed" >&2; exit 1; }
printf '%s\n' "$SIG" > website/models.json.sig
cp website/models.json website/models.json.sig Resources/
echo "Signed models.json; copied to Resources/."
