# Contributing to Sendit

Thanks for helping out! This guide covers building Sendit from source,
debugging, how the code is organised and how releases are made. Coding
conventions and the rules agentic tools follow are in [AGENTS.md](AGENTS.md).

## Requirements

- macOS 14 or later
- Xcode 16+ (Swift 5.10)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- The NDI runtime, from [NDI Tools](https://ndi.video/tools/) or the
  [NDI SDK for Apple](https://ndi.video/sdk). Sendit loads `libndi.dylib` at
  runtime with `dlopen`, so it **builds without it** but can't share until
  it's installed. Never add the NDI SDK to the Xcode project and never bundle
  `libndi.dylib` in the app (NDI's license requires users to install it).

`project.yml` is the single source of truth for the Xcode project. The
generated `Sendit.xcodeproj`, `Sendit/Info.plist` and `Sendit/Sendit.entitlements`
must not be edited by hand: `make gen` overwrites them.

## Build, run, test

```sh
make gen        # generate Sendit.xcodeproj from project.yml
make build      # Debug build
make run        # Debug build, then launch it
make test       # unit tests (SharedKit), via the Sendit scheme
make install    # Release build copied to ~/Applications, then launched
make kill       # quit the running app
make strict-concurrency   # build with complete Swift concurrency checking
```

The same targets build the sister app, Monitorit, when given its scheme:

```sh
make run SCHEME=Monitorit
make install SCHEME=Monitorit
```

Monitorit plays one NDI source at a time for now. Its debug "missing
runtime" switch is `-MonitoritSimulateMissingNDI YES`, and debug builds log
playback statistics (buffer fill, underruns, drift corrections) every 5
seconds. To test playback without a real sender or without hearing it, pass
settings for one launch, e.g. muted:

```sh
make run SCHEME=Monitorit RUN_ARGS='-selectedSourceName "MY-MAC.LOCAL (Sendit)" -isListening YES -isMuted YES'
```

The shared package can also be built and tested on its own, without Xcode's
project:

```sh
swift test --package-path Shared
```

There's no linter; treat compiler warnings (including strict concurrency) as
the static checks.

### Debugging tips

`make run` forwards launch arguments with `RUN_ARGS`. Arguments of the form
`-key value` override `UserDefaults` for that launch only:

```sh
# Show the welcome window again
make run RUN_ARGS="-hasCompletedOnboarding NO"

# Pretend the NDI runtime is missing (debug builds only)
make run RUN_ARGS="-SenditSimulateMissingNDI YES -hasCompletedOnboarding NO"
```

Logs use the `[sendit]` prefix:

```sh
log stream --predicate 'eventMessage CONTAINS "[sendit]"'
```

### Microphone permission during development

Local builds are ad-hoc signed (`CODE_SIGN_IDENTITY: "-"`). Every rebuild
changes the binary's cdhash, and TCC can bind grants to it, so a previous
grant may stop applying. `make install` therefore resets the Microphone grant
before launching the new build, and macOS asks again the first time you share.
If permissions get stuck:

```sh
make reset-tcc
open ~/Applications/Sendit.app
```

Developer ID builds (`make dist`) bind to the Team ID instead, so released
builds don't have this problem.

## How it works

```
AVCaptureDevice (selected audio input)
        │
AVCaptureSession ─► AVCaptureAudioDataOutput (planar Float32)
                                 │
                       AudioStreamer ─► NDISender.sendAudio
                                 │
                       dlopen'd libndi.dylib
                                 │
                          NDI on the LAN
```

The code is split in three:

- `Shared/` is **SharedKit**, a local Swift package linked statically into
  the app. It holds what Sendit and the planned sister app Monitorit (a menu
  bar NDI audio receiver) both need, and must stay free of app-specific
  names: per-app values are passed in, like the updater's
  `UpdateConfiguration`.
- `Sendit/` is the Sendit app itself.
- `Monitorit/` is the sister app that listens to NDI sources. It finds them
  with `NDISourceFinder` and plays them with `SourcePlayer`: an
  `NDIReceiver` feeding a jitter buffer (30, 60 or 150 ms, set in
  Settings), pulled by an AVAudioEngine source node. Each source gets its
  own player and volume on the mixer, so several can play at once; the UI
  picks one for now.

In SharedKit:

- `Audio/JitterBuffer` keeps playback in sync. Sender and listener clocks
  never match exactly, so the buffer would slowly fill up or run dry. A
  controller watches the buffer level (averaged over about a second, so
  bursty network delivery doesn't matter) and plays up to 0.5% faster or
  slower to hold it at the target; the resampler keeps its position
  between audio callbacks, so speed changes are click-free. Its unit tests
  simulate senders running fast and slow; tune it there.

- `NDI/NDILibrary` loads libndi with `dlopen`/`dlsym`: no bridging header,
  no static linking. New NDI functions get a typealias in `NDITypes.swift`
  and a `dlsym` in `NDILibrary.swift`.
- `NDI/NDISender` wraps one NDI sender (audio only, no clocking). Creation
  and destruction run on a dedicated background queue.
- `NDI/NDIReceiver` receives one source's audio (audio-only bandwidth) on
  its own queue and reports connection changes. NDI reconnects by name when
  a source comes back.
- `NDI/NDISourceFinder` discovers NDI sources on its own queue and reports
  the sorted list on the main actor. The find/receive functions are
  optional, so an NDI runtime without them never stops Sendit from loading.
- `Update/` is the self-updater (see [Releases](#releases)).
- `Lifecycle/` holds the termination gate and launch at login.
- `UI/ChecklistRow` is the onboarding checklist line.

In the app:

- `Capture/AudioStreamer` owns the sender and, while needed, an
  `AVCaptureSession`. It announces the source immediately, polls NDI's
  connection count every 250 ms, opens the input when a receiver connects and
  closes it 3 s after the last one leaves. Input changes swap the session
  behind the existing sender, so receivers stay connected. Only a source name
  change recreates the sender, because NDI can't rename a source.
- `State/StreamingController` is the `@MainActor` coordinator behind the menu
  and Settings: preferences, audio-source list, permission state and the
  start/stop lifecycle.
- `Menu/StatusMenuController` builds the menu bar item and menu.
- `UI/` holds Settings and the first-launch onboarding window.

### Menu bar icon states

The icon is `dot.radiowaves.up.forward`, driven by its variable value:

| State | Icon |
|---|---|
| NDI runtime missing | `exclamationmark.triangle` |
| Not sharing | dot only (0%) |
| Shared, nobody connected | all waves lit (100%) |
| Shared, at least one connection | waves loop 0 → 100% (static at 100% with Reduce Motion) |

The number next to it is `NDIlib_send_get_no_connections`, which counts
connections, not receivers: NDI Video Monitor opens two per window.

### App icon

The app icon is drawn by `scripts/render-app-icon.swift`, which writes every
AppIcon size and `docs/sendit-icon.png` for the README:

```sh
make icon
```

The artwork is original on purpose: Apple's SF Symbols license doesn't allow
SF Symbols, or anything confusingly similar, in app icons.

## Commits

Commit messages follow the
[Karma convention](https://karma-runner.github.io/6.4/dev/git-commit-msg.html):
`type(scope): subject`, for example `feat(menu): show listener count`. Types
include `feat`, `fix`, `docs`, `refactor`, `build` and `chore`. In the body,
describe user-visible changes, any new NDI functions or macOS APIs used, and
whether the build and tests pass.

## Releases

Releases are published on
[GitHub Releases](https://github.com/habovh/ndi-sendit/releases), signed with
a Developer ID and notarized, so users can open them without Gatekeeper
warnings.

### One-time setup

1. Enroll in the Apple Developer Program.
2. In Xcode → Settings → Accounts, create a **Developer ID Application**
   certificate and note your Team ID.
3. Create an app-specific password at <https://appleid.apple.com> →
   Sign-In and Security → App-Specific Passwords.
4. Store the notarization credentials in your keychain:
   ```sh
   TEAM_ID=ABCDE12345 make notary-login
   ```
5. Install the GitHub CLI and sign in: `brew install gh && gh auth login`.

Never commit your Team ID to `project.yml`; pass it through the environment.

### Each release

```sh
# 1. Bump MARKETING_VERSION (and CURRENT_PROJECT_VERSION) in project.yml.
make gen

# 2. Build, sign, notarize and staple:
TEAM_ID=ABCDE12345 make dist
#    -> dist/sendit-v<X.Y.Z>.zip and dist/sendit-v<X.Y.Z>.zip.sha256

# 3. Upload both as a DRAFT release v<X.Y.Z> on habovh/ndi-sendit:
make publish

# 4. Review the draft on GitHub and publish it.
```

`make sign` stops after a clean universal Developer ID build and checks:
signature, hardened runtime, Team ID, entitlements (audio input yes, camera
no), the microphone usage description, the version and that no local paths
leak into the binary. `make dist` then notarizes, staples, re-verifies and
writes the archive and checksum. `make publish` re-verifies the checksum and
the archived app's version before uploading. None of them tag, push or
publish anything on their own.

### How updates reach users

The app checks
`https://api.github.com/repos/habovh/ndi-sendit/releases/latest` daily (if
enabled) and from **Check for Updates…**. Drafts and prereleases are ignored,
so nothing goes out until you publish. An update installs only if:

- the tag `v<X.Y.Z>` is newer than the running version;
- the asset is named `sendit-v<X.Y.Z>.zip` and matches
  `sendit-v<X.Y.Z>.zip.sha256` when present;
- the app passes `codesign --verify --deep --strict`, has the same bundle
  identifier, and its version equals the tag;
- it is signed by the same Developer ID team as the running app (a local
  ad-hoc build accepts any Developer ID team).

Keep the asset names unchanged: the updater finds them by that pattern.

## Known limitations

- End-to-end NDI behaviour (discovery, playback, latency) has only been
  checked on a few setups. No latency figures are claimed.
- If capture teardown hangs at quit, the shutdown watchdog lets the app exit
  without unloading NDI rather than risk a crash.
- The NDI loader trusts libraries in the documented SDK and runtime
  install paths.
