#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
MODE="${1:---build}"
[[ "$MODE" == --build || "$MODE" == --notarize ]] || { echo "Usage: $0 [--build|--notarize]" >&2; exit 2; }
IDENTITY="${YAPP_RELEASE_IDENTITY:?Set YAPP_RELEASE_IDENTITY to your Developer ID Application certificate}"
PROFILE="${YAPP_NOTARY_PROFILE:-yapp-notary}"
ROOT="$PWD/build/distribution"
APP="$ROOT/yapp.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
ARCH=$(uname -m)
DMG="$ROOT/yapp-$VERSION-$ARCH.dmg"
if [[ "$MODE" == --notarize ]]; then
    # Validate authentication before spending time building. Credentials stay in Keychain.
    xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null
fi
security find-identity -v -p codesigning | grep -F "\"$IDENTITY\"" >/dev/null || {
    echo "Missing valid signing identity: $IDENTITY" >&2; exit 1;
}
# Models are not bundled: the app downloads them from the signed manifest (website/models.json).
# To bundle local models anyway (offline testing), list them: YAPP_BUNDLE_MODELS="whisper-base.en".
BUNDLE_MODELS="${YAPP_BUNDLE_MODELS:-}"
for model in $BUNDLE_MODELS; do [[ -d "Models/$model" ]] || { echo "Missing model folder: Models/$model" >&2; exit 1; }; done
cmp -s website/models.json Resources/models.json && cmp -s website/models.json.sig Resources/models.json.sig || {
    echo "Resources/models.json(.sig) differ from website/; run ./script/sign-model-manifest.sh" >&2; exit 1; }
swift build -c release
BIN=$(swift build -c release --show-bin-path)
# Rebuild only the disposable distribution directory, never the local development app.
rm -rf "$ROOT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Licenses"
cp "$BIN/yapp" "$APP/Contents/MacOS/yapp"
cp Info.plist "$APP/Contents/Info.plist"
# Diagnostics ingest key: write-only, kept in Keychain and injected here so it is never committed.
DIAG_KEY=$(security find-generic-password -a "$USER" -s yapp-diagnostics-ingest-key -w 2>/dev/null) || {
    echo "Missing Keychain item yapp-diagnostics-ingest-key (see cloudflare/diagnostics/README.md)" >&2; exit 1;
}
/usr/libexec/PlistBuddy -c "Add :YappDiagnosticsKey string $DIAG_KEY" "$APP/Contents/Info.plist"
cp Resources/yapp.icns "$APP/Contents/Resources/yapp.icns"
cp Resources/models.json Resources/models.json.sig "$APP/Contents/Resources/"
for model in $BUNDLE_MODELS; do ditto "Models/$model" "$APP/Contents/Resources/Models/$model"; echo "Bundled model: $model"; done
cp Vendor/WhisperKit/LICENSE "$APP/Contents/Resources/Licenses/WhisperKit-LICENSE"
cp Vendor/WhisperKit/NOTICES "$APP/Contents/Resources/Licenses/WhisperKit-NOTICES"
cp Resources/Licenses/Whisper-LICENSE "$APP/Contents/Resources/Licenses/Whisper-LICENSE"
# FluidAudio ships for the experimental models behind Features.experimentalModels; their models download on request.
cp .build/checkouts/FluidAudio/LICENSE "$APP/Contents/Resources/Licenses/FluidAudio-LICENSE"
cp Resources/Licenses/Parakeet-NOTICE "$APP/Contents/Resources/Licenses/Parakeet-NOTICE"
cp Resources/Licenses/Nemotron-NOTICE "$APP/Contents/Resources/Licenses/Nemotron-NOTICE"
cp LICENSE "$APP/Contents/Resources/Licenses/yapp-GPL-3.0.txt"
while IFS= read -r -d '' bundle; do
    ditto "$bundle" "$APP/Contents/Resources/$(basename "$bundle")"
done < <(find "$BIN" -maxdepth 1 -type d -name '*.bundle' -print0)
# Only the explicitly embedded/signed Sparkle framework may contain nested code.
if find "$APP/Contents/Resources" -type f -exec file {} + | grep -q 'Mach-O'; then
    echo "Nested executable code needs explicit inside-out signing." >&2; exit 1
fi
./script/embed-sparkle.sh "$APP" "$IDENTITY" secure
codesign --force --sign "$IDENTITY" --options runtime --timestamp \
    --entitlements Resources/Release.entitlements "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
if [[ "$MODE" == --notarize ]]; then
    ditto -c -k --keepParent "$APP" "$ROOT/yapp.zip"
    xcrun notarytool submit "$ROOT/yapp.zip" --keychain-profile "$PROFILE" --wait --output-format plist > "$ROOT/app-notarization.plist"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print status' "$ROOT/app-notarization.plist")" == Accepted ]] || {
        echo "Notarization failed; inspect $ROOT/app-notarization.plist and fetch the submission log." >&2; exit 1;
    }
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl --assess --type execute --verbose=2 "$APP"
fi
mkdir "$ROOT/staging"
ditto "$APP" "$ROOT/staging/yapp.app"
ln -s /Applications "$ROOT/staging/Applications"
hdiutil create -volname yapp -srcfolder "$ROOT/staging" -format UDZO -ov "$DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"
codesign --verify --strict --verbose=2 "$DMG"
if [[ "$MODE" == --notarize ]]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait --output-format plist > "$ROOT/dmg-notarization.plist"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print status' "$ROOT/dmg-notarization.plist")" == Accepted ]] || exit 1
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
    echo "Notarized DMG: $DMG"
else
    echo "Signed DMG (NOT notarized; do not publish yet): $DMG"
fi
(cd "$ROOT" && shasum -a 256 "$(basename "$DMG")") > "$DMG.sha256"
# Legacy stable filename for older /releases/latest/download/ links (pre-lowercase rename). Keep the versioned
# artifact too, so existing direct download links and checksums remain valid.
cp "$DMG" "$ROOT/Yapp-$ARCH.dmg"
(cd "$ROOT" && shasum -a 256 "Yapp-$ARCH.dmg") > "$ROOT/Yapp-$ARCH.dmg.sha256"
if [[ "$MODE" == --notarize ]]; then
    # Re-archive after stapling; this is the exact archive Sparkle will verify/install.
    mkdir -p "$ROOT/updates"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ROOT/updates/yapp-$VERSION-$ARCH.zip"
    ./script/generate-appcast.sh "$ROOT/updates"
fi
