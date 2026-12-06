# yapp

Runtime snapshot: 2026-11-01. Keep this guide concise; update it when architectural
choices or requirements change, not for routine implementation changes.

## Runtime architecture

- Native macOS menu-bar app: SwiftUI UI with small AppKit bridges. No Dock icon
  or main window; a nonactivating activity bar, About dialog, on-demand diagnostic sharing dialog,
  and the flag-gated Sonoscope window are allowed.
- Holding the shortcut during a quick model load shows an indeterminate preparation pill;
  continue into recording only if still held when ready. Early release cancels. While a
  "Preparing… N%" step is showing (download or model switch), the shortcut does nothing but
  bounce the pill.
- Flow: hold shortcut → capture focused text field (no field: record nothing, shake the pill,
  "Click into a text field first"; one check for every app, tutorial box and Sonoscope excepted)
  → record audio → release → reject near-silence → transcribe locally → filter non-speech labels
  → validate focus → paste → delete temporary audio. Electron apps are asked for their AX tree
  (AXManualAccessibility) on activation; never set AXEnhancedUserInterface (breaks window managers).
- AppKit global/local event monitors detect shortcuts using Accessibility access.
  The old Input Monitoring backend is diagnostic-only; no automatic fallback.
- A main-actor-owned dictation session coordinates state and cleanup. Keep
  recording/inference out of keyboard callbacks and prevent overlapping sessions.
- Updates: Sparkle 2 is initialized only by Check for Updates…; no scheduled checks,
  automatic downloads/installs, or profiling. HTTPS appcast is published by Pages;
  archives on GitHub Releases require Ed25519 signatures. Private key stays in Keychain.
- AVFoundation captures microphone audio. The dictation model is set in `Resources/models.json`
  (default `moondream/parakeet-ultra`, run by FluidAudio/Core ML), loaded at launch. That catalog
  lists every model by its Hugging Face id, the pinned Core ML repo commits to download, and the
  engine that runs it. Models are not bundled or supplied by macOS: `ModelStore` downloads them,
  verifies every file against Hugging Face's published hash, resumes and retries, and keeps each in
  ~/Library/Application Support/com.zeroslop.yapp/Models/<org>/<name>/ with a `.yapp-model.json`
  (id, version, commits), replacing an older version only once a new one is complete. First launch
  shows one "Preparing… N%" step with the spinning yappman while it downloads.
- Feature flags: `Feature` (Support/Features.swift) lists each unfinished feature with a title and
  summary; `Features.isOn(_:)` reads the `features` dictionary in yapp's preferences once at
  launch (`defaults write com.zeroslop.yapp features -dict-add liveCaptions -bool true`). No UI
  yet. Off means inert: no menu item, nothing runs or downloads. `liveCaptions`: Advanced →
  Live Captions (Nemotron streaming, downloaded when turned on). `sonoscope`: Advanced → Sonoscope (Profiling), a window with a live
  waveform (tapped only during dictation, only while the window is open), the last transcript
  (memory only, cleared on close), and a model menu to choose the dictation model. Remove a feature once it ships.

## Requirements and constraints

- **Offline:** dictation runs on-device. Model downloads happen only to set up a model
  (first launch, or turning a model-backed feature on), always with visible progress; never
  fall back to cloud services. Once a model is installed, nothing needs the network.
  `YAPP_BUNDLE_MODELS` can bundle local Models/<id>/ folders for offline testing; never commit models.
- **Permissions:** Microphone and Accessibility only for the normal flow. A one-time nonactivating tutorial appears after permissions; an initial Preparing screen waits for model readiness before practice begins;
  it centers a transient practice box and explains the real activity pill. Shortcut holds dictate into that box until
  dismissed with Escape; show the close hint after the first successful result.
  Never paste practice text into another app. Request Microphone at first launch, then Accessibility; never
  start recording merely because permission was granted. The Accessibility-only listener is verified on the development
  Mac; clean-install and supported-macOS testing remain release requirements.
- **Safe insertion:** use normal Paste only into the original, still-focused,
  non-secure input. Restore the clipboard only if it has not changed meanwhile.
- **Session safety:** silence, cancellation, and errors insert nothing. Ignore stale
  permission callbacks; recover from lost key releases without leaving capture active.
- **Diagnostics:** One fixed event stream to Apple unified logging. No verbosity setting or local export.
  Remote upload only via opt-in Share Diagnostics (off by default; persists until stopped): batches events recorded
  after enabling, with an anonymous installation ID, to the `cloudflare/diagnostics` Worker. Stop sends queued events, then stops.
  The write-only ingest key is injected at release from Keychain, never committed. Dictation itself stays offline. Track each dictation from accepted press to one terminal outcome; release ends capture. Log timings and controlled metadata only. Disable dependency text/token logging.
- **Privacy:** no persistent transcript history. Clean up temporary audio on normal
  completion, cancellation, failure, and shutdown. Never log speech, typed text,
  clipboard contents, or secrets. Crash cleanup is not guaranteed.
- **System settings:** save Fn's previous Globe action before disabling it; restore
  it when the user selects another shortcut. Preserve unrelated settings.
- **Identity:** keep `com.zeroslop.yapp`, signing requirements, and app location
  stable. Use certificate-based signing; no silent ad-hoc fallback. Private keys
  stay in Keychain. Public downloads need a separate Developer ID/notarization setup.
- **Product:** user-facing creator credit is **Vardaan**, linked to `https://github.com/avardaan`. Keep internal bundle/signing identifiers unchanged. Keep the UI quiet and preserve
  input focus. Preserve third-party licenses and attribution.
- **Changes:** make meaningful local commits on `main`; publish only when requested; source, releases, and Pages share `avardaan/yapp`. Never commit secrets, signing configuration, models, or build output.
- **Models:** benchmark replacements rather than guessing from parameter counts.
  Distinguish download size, process memory, accelerator allocations, and peak use.
  `yapp-bench` is a future direction, not an existing subsystem.

For an authorized wipe/reinstall test, follow `docs/fresh-install-test.md`.
Preserve project assets and Keychain credentials; prepare the latest notarized DMG
before resetting state, and restore the saved Globe action before deleting defaults.
