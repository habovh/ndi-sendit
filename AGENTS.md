# AGENTS.md

## Purpose
- Repository guidance for agentic coding tools working in Sendit.
- Project is a macOS menu bar app that shares an audio input (mic, interface,
  virtual device) as an audio-only NDI source (SwiftUI + AppKit). UI calls
  it an "audio source"; only TCC wording says "Microphone" (macOS's term).
- App targets: `Sendit` and its sister app `Monitorit` (menu bar NDI audio
  receiver: discovers sources and plays the selected one; shipped
  alongside Sendit since 1.0.0). Shared code: the `SharedKit` local Swift package in `Shared/`,
  linked statically into both. Tests: `SharedKitTests`, run from either
  scheme.

## Repository Layout
- `project.yml` — xcodegen manifest. Single source of truth for the Xcode project.
- `Sendit/` — the Sendit app: Swift sources, entitlements, Info.plist, assets.
  - `Capture/` — `AudioStreamer` (AVCaptureSession audio input → NDI).
  - `State/` — `StreamingController` (the @MainActor ObservableObject).
  - `Menu/` — NSStatusItem/NSMenu controller.
  - `UI/` — SwiftUI Settings view and first-launch `OnboardingView`
    (shown once, gated by the `hasCompletedOnboarding` default in AppDelegate;
    closing the window counts as completed).
- `Monitorit/` — the Monitorit app (bundle ID `io.becker.ndi-monitorit`,
  same version as Sendit).
  - `State/` — `MonitorController` (@MainActor: NDI runtime, discovered
    sources, playback reconcile loop; persists `selectedSourceName`,
    `isListening`, `isMuted`, `outputDeviceUID`, `bufferSize` (30 / 60 /
    150 ms), per-source `sourceVolumes`). Dead-source guard: a source is
    only dialed while discovery announces it (or it is still connected);
    a player disconnected for 5 s is parked (receiver destroyed). While
    parked, `TCPProbe` checks the source's address with one TCP
    connection every 5 s (10 s after a minute) and resumes once it
    answers; also re-armed on rediscovery, an address change or a user
    action; no address → timed retries (10 s → 2 min). Reason: on an
    abrupt source power-off, libndi redials the dead address in a tight
    loop, millions of TCP flows that flood network filters like Little
    Snitch, and discovery keeps listing the dead source. Keep it.
  - `Audio/` — playback. `SourcePlayer` = `NDIReceiver` → SharedKit's
    `JitterBuffer` → `AVAudioSourceNode` on `AudioOutputEngine`'s mixer,
    one player per source with its own volume (built for several sources;
    the UI picks one for now). Each node runs at the source's rate (the
    mixer resamples) and captures its own `JitterBuffer`; a rate change
    replaces the node + buffer pair. Render thread: no allocation, no
    logging.
    `OutputDevices` enumerates Core Audio outputs by UID. The engine only
    runs while a node is attached, and is rebuilt to switch devices.
  - `Menu/` — menubar item: Listen, status, volume + level meter, Mute,
    sources grouped by machine, Output submenu.
  - `UI/` — Settings and first-launch `OnboardingView`.
  - Monitorit uses no microphone: no audio-input entitlement, no
    `NSMicrophoneUsageDescription`. It declares
    `NSLocalNetworkUsageDescription` for NDI discovery.
  - Ships in every release, next to Sendit (see Release / Distribution).
- `Shared/` — `SharedKit` Swift package (`Package.swift`, tools 5.10, macOS 14,
  strict concurrency on), code both apps use:
  - `Sources/SharedKit/NDI/` — runtime loader, C-struct mirrors, `NDISender`,
    `NDIReceiver` (audio-only receive loop, copies planar Float32 out of
    each frame, reports connection changes; reconnects by name),
    `NDISourceFinder` (discovery on its own queue, delivers sorted
    `NDISource` lists on the main actor). Find/receive entry points are
    resolved with `try?` (`NDILibrary.supportsReceiving`), so a runtime
    without them never breaks Sendit.
  - `Sources/SharedKit/Update/` — self-updater, configured per app with
    `UpdateConfiguration` (repository, asset prefix, product name). Both
    apps share one version and one release per version, tagged `v<X.Y.Z>`;
    each reads the release list and installs its own exact asset
    `<assetPrefix>-v<X.Y.Z>.zip`. Check frequency (`UpdateCheckFrequency`:
    never / daily / weekly (default) / monthly) is a user setting.
  - `Sources/SharedKit/Lifecycle/` — termination gate,
    `LaunchAtLoginController` (SMAppService).
  - `Sources/SharedKit/Audio/` — `JitterBuffer` (+ internal
    `StereoRingBuffer`): priming, PI drift control on the ~1 s smoothed
    fill (max ±0.5%), continuous linear-interpolation resampler whose phase
    carries across render calls, resync above 4x target. Unit-tested with
    simulated drift in `JitterBufferTests`; retune there first.
  - `Sources/SharedKit/UI/` — `ChecklistRow` for onboarding windows.
  - `Tests/SharedKitTests/` — updater logic, `NDISource` names, and
    `JitterBuffer` (drift, continuity, underrun, resync) tests.
- `scripts/render-app-icon.swift <sendit|monitorit> <appiconset> [readme.png]`
  — draws both apps' icons (all AppIcon sizes + `docs/<app>-icon.png` for
  the README); run via `make icon`. Sendit: radio-tower tip bottom-left,
  waves out to the top-right; Monitorit mirrors it: headphones bottom-right,
  waves arriving from the top-left; same paper tile and blue→teal glyph.
  The artwork is original on purpose: SF Symbols must not be used in app
  icons.
- `README.md` — end-user facing (what Sendit is, install, usage). Keep
  developer details in `CONTRIBUTING.md` (build, debug, architecture,
  releases).
- `Makefile` — `make gen | open | build | release | run | clean`. Targets act
  on Sendit; pass `SCHEME=Monitorit` to build/run/install/kill Monitorit.
  Both apps share one version (`MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`
  in the top-level `settings` of `project.yml`); any change bumps it.
  `make sign` handles one app (`SCHEME`), applies per-app entitlement/usage
  rules (see `REQUIRED_ENTITLEMENTS`), requires a clean working tree and
  records the built commit. `make dist` signs and notarizes every app in
  `APPS` into `dist/`; `make publish` tags that commit `v<X.Y.Z>` (it must
  be on `origin/main`), pushes the tag, then creates one draft release with
  both archives (`--verify-tag`).

## Tooling / Environment
- Xcode 16+ required (Swift 5.10, macOS 14+ deployment target).
- `xcodegen` required to materialize `Sendit.xcodeproj`. Install with
  `brew install xcodegen`; then `make gen`.
- `libndi.dylib` is loaded at runtime via `dlopen`, never linked. The
  **Embed NDI Runtime** build phase (`scripts/embed-ndi-runtime.sh`) copies
  it from `/Library/NDI SDK for Apple/` (`NDI_SDK_DIR`) into
  `Contents/Frameworks`, plus notices into `Contents/Resources/NDI`.
  Without the SDK, Debug builds skip the copy (the loader falls back to
  system paths) and Release builds fail. Do not add the NDI SDK to the Xcode
  project file and never commit `libndi.dylib`.

## Build Commands
- Generate project:      `make gen`
- Open in Xcode:         `make open`
- Debug build (CLI):     `make build`
- Release build (CLI):   `make release`
- Launch .app:           `make run`
- Clean:                 `make clean`

Raw xcodebuild equivalents:
```sh
xcodebuild -project Sendit.xcodeproj -scheme Sendit \
  -configuration Debug -destination 'platform=macOS' build
```

## Release / Distribution
- Default local builds are ad-hoc signed (`CODE_SIGN_IDENTITY: "-"` in
  `project.yml`). `make install` and `make run` use this. Good for dev,
  not good for handing to anyone else.
- For a signed+notarized release go through `make dist`. Required env:
  ```sh
  TEAM_ID=ABCDE12345 make dist
  ```
  Signing identity defaults to `Developer ID Application`. Notary
  credentials are loaded from the keychain profile in `NOTARY_PROFILE`
  (default: `SENDIT_NOTARY`). Store them once via `make notary-login`.
- `make dist` does: sign Release build → verify codesign → zip → notarize
  via `xcrun notarytool submit --wait` → staple ticket → re-zip → sha256.
- Do NOT commit a Team ID to `project.yml`. Keep it in env.
- Releases bundle `libndi.dylib` unmodified, under the NDI SDK License
  Agreement accepted by the maintainer: keep NDI's signature (never
  re-sign, thin or strip it, hence `disable-library-validation`), ship
  `libndi_licenses.txt` and `LICENSE-NDI-RUNTIME.txt` (the clause 3d terms)
  with it, and build each release with an SDK less than 30 days old if one
  exists. `make sign` enforces all of it.

## Test Commands
```sh
xcodebuild -project Sendit.xcodeproj -scheme Sendit \
  -destination 'platform=macOS' test
```

## Lint / Static Checks
- No dedicated linter configured. Treat `xcodebuild` warnings as the primary
  static-check signal. Do not add linters unless explicitly requested.

## Architecture Notes (Important)
- `SenditApp.swift` is the `@main` entry point; it uses
  `@NSApplicationDelegateAdaptor` because menubar apps still need
  `NSStatusItem` wiring via AppKit.
- `AppDelegate` is `@MainActor` and owns the `StreamingController` plus the
  `StatusMenuController`.
- `StreamingController` (`@MainActor`, `ObservableObject`) coordinates:
  - NDI runtime loading
  - audio source enumeration (refreshed on AVCaptureDevice connect/disconnect)
  - start/stop lifecycle of the single audio source
  - live `listenerCount` (NDI connection count, pushed by `AudioStreamer`
    on change; `nil` when not sharing) shown next to the menubar icon
  - published `capturingDeviceID` (input actually open, `nil` while closed)
  - persisted preferences (`UserDefaults`:
    sourceName (empty = "Sendit"), selectedAudioSourceID, capturesOnDemand,
    startsSharingOnLaunch). The NDI source name is exactly the source name;
    the runtime prefixes it with the uppercased hostname.
  - start-sharing-on-launch at the end of `boot()`
  - the microphone TCC gate (requested when sharing starts — never from a
    receiver connecting — so prompts only follow a user action or launch)
- `AudioStreamer` is NOT @MainActor — capture delivery must never touch the
  main actor on the hot path. AVCaptureSession configuration and blocking
  start/stop run on `sessionQueue`; audio delivery stays on `audioQueue`.
  `AVCaptureAudioDataOutput.audioSettings` requests planar Float32 so every
  device format reaches NDI. At most one audio source runs at a time.
- On-demand capture (`capturesOnDemand`, default on): `start()` only
  announces the NDI sender. The 250 ms connection poll (on `audioQueue`) hops to
  the main actor on change; ≥1 receiver opens the AVCaptureSession, 0
  receivers closes it after `idleCaptureGracePeriod` (3 s). Session
  open/close is serialized by a main-actor reconcile loop (`captureTask`);
  `stop()` awaits it before tearing down. System Default is resolved each
  time capture opens. A capture failure posts `.audioStreamFailed`, which
  stops sharing and surfaces the error.
- Input / capture-mode changes go through `AudioStreamer.apply(_:)`: the
  sender stays up and the reconcile loop swaps the session (it compares
  `sessionRequestedDeviceID` with `settings.deviceID`). Only a source-name
  change recreates the sender — NDI cannot rename a sender, and receivers
  track sources by name, so never put the device name in the source name.
- Metadata: `publishMetadata()` sends `<ndi_product>` + `<sendit_audio_source
  name=…>` as connection metadata and as a metadata frame, on start, on input
  switch and when capture opens. It runs on `audioQueue` (serialized with
  audio sends, drained before sender destruction). Metadata symbols are
  resolved with `try?` so an old runtime without them still streams.
- Audio-only by design: no ScreenCaptureKit, no camera, no video frames.
  Do not reintroduce them — they bring back Screen Recording / Camera TCC
  prompts and entitlements.
- SharedKit stays app-agnostic: no Sendit names, bundle IDs or strings in
  it; per-app values come in as parameters (e.g. `UpdateConfiguration`).
  Make only what an app needs `public`. Log through `sharedKitLog(_:)`, which
  prefixes messages with the host app's name (`[sendit]`).
- `UpdateController` (@MainActor, owned by AppDelegate, created with
  Sendit's `UpdateConfiguration`) self-updates the app:
  checks the release list of repo `habovh/ndi-sendit-monitorit` on the user's
  chosen schedule and on demand,
  then downloads the release zip, verifies sha256 + `codesign --verify` +
  Team ID match (ad-hoc dev builds accept any Developer ID team), swaps the
  bundle via same-volume renames, and relaunches after graceful termination.
  It installs at `AppLocation.originalBundleURL`, never `Bundle.main`
  directly: under Gatekeeper App Translocation the running bundle is a
  read-only copy, and the real one (e.g. in /Applications) is replaced.
  Pure logic lives in `UpdateModels.swift` and is covered by unit tests.
  Release tags must stay `v<X.Y.Z>` and asset names `<app>-v<X.Y.Z>.zip`
  (+ `.zip.sha256`) — the updater resolves them by that convention.
- `NDILibrary` is a singleton that dlopen's libndi.dylib. All NDI C entry
  points are resolved via `dlsym` and stored as `@convention(c)` function
  pointers in `Shared/Sources/SharedKit/NDI/NDITypes.swift`. Do not
  introduce a bridging header.
- `NDISender` creation and destruction run on its dedicated off-main lifecycle
  queue. Graceful teardown awaits explicit destruction after callback drains;
  RAII provides a defensive off-main fallback. One sender for the audio
  source; it is created with `clock_video` and `clock_audio` both false.

## Code Style Guidelines

### Imports
- Apple frameworks first, then third-party modules (none right now).
- One import per line.
- Avoid unused imports.

### Formatting
- 4-space indentation, no tabs.
- Match existing brace style in Swift files (`if`, `switch`, `Task`, closures).
- Prefer line breaks for long initializers over horizontal compression.
- Group related logic with `// MARK:` sections in larger files.

### Types and Declarations
- `struct` for SwiftUI views, value types, and mirrors of NDI C structs.
- `class` (usually `final`) for `ObservableObject`, `NS*` subclasses,
  `AudioStreamer`, and `NDISender`.
- `enum` for modes, state, and preference keys.
- Use `private`/`fileprivate` aggressively.
- Maintain `@MainActor` isolation for UI/app orchestration types.
- When crossing async/background work back to UI, hop to the main actor
  explicitly (`Task { @MainActor in ... }` or `MainActor.run { ... }`).

### Naming Conventions
- Types: `UpperCamelCase` (`AudioStreamer`, `StreamingController`).
- Properties/functions/locals: `lowerCamelCase`.
- Boolean names as predicates (`isStreaming`, `ndiReady`).
- Keep NDI C struct/function names exactly as in the NDI SDK headers
  (`NDIlib_audio_frame_v3_t`) to make grepping against docs easy.

### Concurrency and Async Work
- Use `Task { ... }` for async work triggered from sync callbacks.
- Never block the main thread with capture I/O or NDI calls.
- Audio delivery callbacks run on `audioQueue` — do not `Task.detached` out
  of them unless absolutely required; just do the NDI call inline.

### Error Handling
- Prefer graceful fallback over hard failure.
- NDI runtime missing (damaged app, or a dev build without the SDK) →
  surface a menubar error and link to ndi.video/sdk; do not crash.
- Microphone permission denied → disable "Share Audio Source" and offer
  "Open Privacy Settings…" in the menu; do not nag with alerts.
- Use `NSLog` for diagnostic output in capture/NDI paths; avoid `print`.

### State Management and Side Effects
- `LSUIElement` must stay true. Do not introduce a Dock icon or main window.
- Do not add app sandbox entitlements — dlopen of an NDI runtime
  and NDI networking need per-feature setup we haven't done.
- Keep permissions minimal: the only TCC permission is Microphone, the only
  device entitlement is `com.apple.security.device.audio-input`.
- Preserve the menubar-only activation policy: `NSApp.setActivationPolicy(.accessory)`.
- Launch at login uses `SMAppService.mainApp`; the system login-item state is
  the source of truth, never mirror it into `UserDefaults`.

### NDI trademark / licensing
- Keep the "About NDI®" menu item and Settings footer referring to NDI as a
  registered trademark of Vizrt NDI AB.
- Do NOT change the NDI source naming scheme to drop the attribution.
- Keep `LICENSE-NDI-RUNTIME.txt` and Settings' `NDIRuntimeSection` (NDI
  copyright, runtime license, third-party notices) in both apps.

## Ad-hoc TCC quirk (important for the install loop)
- Every `make install` produces a new cdhash (ad-hoc signing is content-
  addressable), which can orphan a stored TCC grant.
- `make install` therefore runs `tccutil reset Microphone` right before
  launching the freshly installed .app. This is intentional; do not remove
  it. macOS then shows its native prompt the first time "Share Audio Source"
  is clicked.
- `make reset-tcc` exists as a standalone escape hatch.
- When signing with a real Developer ID (`make dist`), TCC binds to Team
  ID instead, and the reset-on-install hack is no longer necessary.

## Change Safety Checklist (for agents)
- Run `make gen && make build` after code changes.
- If you modify any file under `Sendit/` you usually don't need to re-run
  `make gen`; xcodegen picks up files by path. Files under `Shared/` are
  picked up by Swift Package Manager automatically. Re-run it when adding a new
  file AND you don't see it in Xcode, or when editing `project.yml`.
- Both apps have shipped (1.0.0): any `UserDefaults` key change needs
  migration logic (`StreamingController.init` / `MonitorController.init`).
- `Sendit/Sendit.entitlements` and `Sendit/Info.plist` are GENERATED by
  xcodegen from the `entitlements.properties` and `info.properties` blocks
  in `project.yml`. Never edit the generated files directly — `make gen`
  silently overwrites them.
- Hardened-runtime (release) builds require
  `com.apple.security.device.audio-input` or macOS silently denies
  microphone access with no prompt; a missing `NSMicrophoneUsageDescription`
  makes TCC kill the app on first access. Ad-hoc dev builds mask both failure
  modes because hardened runtime is disabled. The `make sign` gate verifies
  the audio entitlement and usage description, and rejects the camera
  entitlement.
- If you change entitlements, re-verify microphone capture in a fresh `.app`.
- Never introduce a bridging header for NDI. If you need a new NDI symbol,
  add the typealias to `NDITypes.swift` and `dlsym` it in `NDILibrary.swift`
  (both in `Shared/Sources/SharedKit/NDI/`).
- After changing `Shared/`, also run `swift test --package-path Shared` (or
  `make test`) and keep it warning-free.

## Commit / PR Notes (If Requested)
- Summarize user-visible behavior changes.
- Mention any new NDI symbols resolved or macOS APIs relied on.
- Note whether the build and automated tests succeed.
