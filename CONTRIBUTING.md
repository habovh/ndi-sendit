# Contributing to Sendit

Thanks for helping out! This guide covers building Sendit from source,
debugging, how the code is organised and how releases are made. Coding
conventions and the rules agentic tools follow are in [AGENTS.md](AGENTS.md).

## Requirements

- macOS 14 or later
- Xcode 16+ (Swift 5.10)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- The [NDI SDK for Apple](https://ndi.video/sdk), installed in
  `/Library/NDI SDK for Apple` (override with `NDI_SDK_DIR`). Downloading it
  means accepting the NDI SDK License Agreement yourself. Each build's
  **Embed NDI Runtime** phase (`scripts/embed-ndi-runtime.sh`) copies
  `libndi.dylib` into `Contents/Frameworks`, and `libndi_licenses.txt`,
  `Version.txt` and `LICENSE-NDI-RUNTIME.txt` into `Contents/Resources/NDI`.
  The apps load the runtime with `dlopen`, bundled copy first. Debug builds
  without the SDK skip the copy and fall back to a system runtime; Release
  builds fail. Never add the SDK to the Xcode project and never commit
  `libndi.dylib`.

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

### App icons

Both app icons are drawn by `scripts/render-app-icon.swift`, which writes
every AppIcon size plus `docs/sendit-icon.png` and `docs/monitorit-icon.png`
for the README. They are a mirrored pair on the same white tile: Sendit's
radio tower sends waves out to the top-right, Monitorit's headphones receive
them from the top-left.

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

Both apps are released from this repository on
[GitHub Releases](https://github.com/habovh/ndi-sendit-monitorit/releases), signed with
a Developer ID and notarized, so users can open them without Gatekeeper
warnings. Both apps share one version and ship together: each release is
tagged `v<X.Y.Z>` and carries `sendit-v<X.Y.Z>.zip` and
`monitorit-v<X.Y.Z>.zip` (each with a `.sha256`). Any change to either app
bumps the version, and both apps then offer the update.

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
# 1. Install the latest NDI SDK for Apple from https://ndi.video/sdk.
#    Bump MARKETING_VERSION and CURRENT_PROJECT_VERSION in the top-level
#    settings block of project.yml (shared by both apps), write the notes
#    in docs/release-notes/v<X.Y.Z>.md (optional), commit, and push to
#    main.
make gen

# 2. Build, sign, notarize and staple both apps:
TEAM_ID=ABCDE12345 make dist
#    -> dist/sendit-v<X.Y.Z>.zip, dist/monitorit-v<X.Y.Z>.zip (+ .sha256)

# 3. Tag the built commit v<X.Y.Z>, push the tag, and upload one DRAFT
#    release with both apps to habovh/ndi-sendit-monitorit:
make publish

# 4. Review the draft on GitHub and publish it.
```

`make dist` runs `make sign` and then notarizes each app in turn (`make
sign SCHEME=Monitorit` checks one app on its own). `make sign` refuses to
build from a working tree with uncommitted or untracked files, so every
release matches a commit. It stops after a clean universal Developer ID
build and checks:
signature, hardened runtime, Team ID, the version, that no local paths leak
into the binary, the bundled NDI runtime, and the app's own entitlement and
privacy rules:

| App | Must have | Must not have | Usage description |
|---|---|---|---|
| Sendit | audio input | camera | `NSMicrophoneUsageDescription` |
| Monitorit | — | audio input, camera | `NSLocalNetworkUsageDescription` |

Bundled NDI runtime, checked for every app:

- **SDK age.** The NDI SDK License Agreement (2b) requires a release to use
  an SDK less than 30 days old if one exists. `make sign` reads the date in
  the SDK's `Version.txt` and stops at 30 days or more. Install the latest
  SDK, or pass `NDI_SDK_IS_LATEST=1` when the old one is still the latest.
- **Unmodified copy.** `Contents/Frameworks/libndi.dylib` must be
  byte-identical to the SDK's, universal and still signed by NDI's team
  (`W8U66ET244`). The license forbids modifying it, so it is never
  re-signed or thinned; that is why both apps keep
  `com.apple.security.cs.disable-library-validation`.
- **Notices.** `Contents/Resources/NDI` must hold `libndi_licenses.txt`,
  `Version.txt` and the repository's `LICENSE-NDI-RUNTIME.txt`, the terms
  the license (3d) requires for anyone receiving the runtime. Settings → NDI
  opens both text files.

A new app needs its own row near `REQUIRED_ENTITLEMENTS` in the Makefile
and an entry in `APPS`; `make sign` refuses unknown schemes. `make dist`
then notarizes, staples, re-verifies and writes each archive and checksum,
plus `<app>-v<X.Y.Z>.commit` with the commit that was built (kept locally,
never uploaded). It stops if the apps were built from different commits.

`make publish` re-verifies both checksums, both archived apps' version and
that they come from the same commit, then:

1. stops if a release for the tag already exists;
2. checks the built commit is on `origin/main` (push it first otherwise);
3. creates the annotated tag `v<X.Y.Z>` on that commit and pushes it, or
   reuses the tag if it already points there (a rerun after a failed
   upload), and stops if it points anywhere else;
4. creates one draft release on that tag with both archives and checksums,
   described by `docs/release-notes/v<X.Y.Z>.md` if it exists (override
   with `RELEASE_NOTES=path`), or by GitHub's generated notes otherwise.

The tag is public as soon as it's pushed, but nothing reaches users until
you publish the draft. To start over, delete the draft and the tag
(`git push origin :refs/tags/<tag>` and `git tag -d <tag>`). `RELEASE_REMOTE`
and `RELEASE_BRANCH` (default `origin`, `main`) change where it looks.

### How updates reach users

Each app reads the repository's recent releases
(`https://api.github.com/repos/habovh/ndi-sendit-monitorit/releases`) on the
schedule picked in **Settings → Updates** (never, daily, weekly by default,
or monthly) and from **Check for Updates…**. It considers published,
non-prerelease releases tagged `v<X.Y.Z>`. Nothing goes out until you
publish a draft. An update installs only if:

- the tag `v<X.Y.Z>` is newer than the running version;
- the release has the app's own asset `<app>-v<X.Y.Z>.zip` (no other name
  is accepted) and it matches `<app>-v<X.Y.Z>.zip.sha256` when present;
- the app passes `codesign --verify --deep --strict`, has the same bundle
  identifier, and its version equals the tag;
- it is signed by the same Developer ID team as the running app (a local
  ad-hoc build accepts any Developer ID team).

Keep tag and asset names unchanged: the updater finds them by that pattern.

## Known limitations

- End-to-end NDI behaviour (discovery, playback, latency) has only been
  checked on a few setups. No latency figures are claimed.
- If capture teardown hangs at quit, the shutdown watchdog lets the app exit
  without unloading NDI rather than risk a crash.
- The NDI loader tries the bundled runtime first, then trusts libraries in
  the documented SDK and runtime install paths.
