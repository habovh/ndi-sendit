<p align="center">
  <img src="docs/sendit-icon.png" width="160" alt="Sendit app icon: a radio tower broadcasting waves">
</p>

# Sendit for NDI®

Native macOS menubar app that shares any audio input on your Mac (a
microphone, an audio interface, a virtual device) as an audio-only NDI® source
on the LAN, so any other NDI-capable device on your network can listen to it.
No OBS and no virtual audio driver required.

One menubar icon. One click to start sharing.

```
🎙 2
─────
  ✓ Share Audio Source  ·  2 listeners
      Input open: Elgato Wave:3
─────
  Audio Source
    System Default
  ✓ Elgato Wave:3
    MacBook Pro Microphone
─────
  Settings…                   ⌘,
  Check for Updates…
─────
  Quit Sendit                ⌘Q
```

The menubar icon is `dot.radiowaves.up.forward`, driven by its variable value:

| State | Icon |
|---|---|
| NDI runtime missing | `exclamationmark.triangle` |
| Not sharing / error | dot only (0%) |
| Shared, nobody connected | all waves lit (100%) |
| Shared, at least one receiver | waves ramp 0 → 100% in a loop |

With **Reduce Motion** enabled, the listened-to state holds at 100% instead
of animating. While the source is available, the connection count appears
next to the icon, including `0`.

The count is NDI's own connection count (`NDIlib_send_get_no_connections`,
polled every 250 ms). It counts connections, not apps or people, and some
receivers open more than one: NDI Video Monitor, for example, opens two, so a
single Video Monitor window shows as `2`.

## Always-on sharing and privacy

For a "set and forget" setup, turn on **Settings → General**:

- **Open at login**: registers through `SMAppService`, so it also appears in
  System Settings → General → Login Items.
- **Start sharing when Sendit opens**: announces the source right after
  launch.

**Settings → Audio source → Open input only while someone is listening** is
on by default. The NDI source stays visible on the network the whole time,
but Sendit opens the audio device only while at least one receiver is
connected, and closes it 3 seconds after the last one disconnects. macOS's
orange microphone indicator, and the input itself, are only active while
someone is actually listening. The menu shows **Standby** or **Input open**
under **Share Audio Source**. The trade-off: the first moment of audio after
a receiver connects can be lost while the device opens. Turn the option off
to keep the input open whenever the source is shared.

Any NDI client that connects counts as a listener, including monitoring
tools that briefly connect to preview a source.

## First launch

On first launch Sendit opens a short welcome window: what the app does, who
made it, and a checklist:

- **NDI Runtime**: shows whether `libndi` was found, links to NDI Tools, and
  has **Check Again** for after you install it.
- **Microphone Access**: **Allow…** shows macOS's prompt right away, so it
  doesn't interrupt your first share. If access was denied, the button opens
  Privacy Settings instead.
- Optional **Open at login** and **Start sharing when Sendit opens**.

Nothing there is required. Closing the window is fine, and every item can be
done later. Reopen it from **Settings → General → Show Welcome Guide…**, or
from **Set Up NDI Runtime…** in the menu while the runtime is missing.

## Permissions

Sendit only asks for **Microphone** access (macOS's name for any audio
input), the first time you start sharing. The prompt never comes from a
receiver connecting. It does not use Screen Recording, Camera, or any other privacy
permission. The hardened-runtime entitlements are limited to
`com.apple.security.device.audio-input` plus
`com.apple.security.cs.disable-library-validation` (needed to `dlopen` the
user-installed `libndi.dylib`).

If access was denied, the menu shows **Open Privacy Settings…**, which goes to
System Settings → Privacy & Security → Microphone.

## Requirements

- macOS 14.0 or later
- Xcode 16+ (Swift 5.10)
- [NDI SDK for Apple](https://ndi.video/sdk) installed at
  `/Library/NDI SDK for Apple/`. It's free from ndi.video.

## Build & install

```sh
brew install xcodegen
make gen        # generates Sendit.xcodeproj from project.yml
make install    # Release-builds and copies Sendit.app into ~/Applications
# or, for iterating:
make run        # builds Debug and launches from DerivedData
make kill       # stop the running menubar app
```

## Choosing an audio source

The picker (in the menubar and in **Settings → Audio source**) lists
`System Default` plus every input macOS sees: the built-in mic, USB mics and
interfaces, AirPods, iPhone microphones, and virtual devices such as
Loopback or BlackHole. The list refreshes when devices
connect or disconnect. Your choice is remembered. If that device is later
unplugged, Sendit keeps the selection visible as unavailable so you can
plug it back in, switch to `System Default`, or pick another input.

Switching the audio source (or the on-demand option) while sharing is
seamless for receivers: the NDI source stays up and only the capture device
behind it is swapped, so receivers hear a short gap but stay connected.
Changing the **source name** renames the NDI source, which needs a new
sender; receivers then have to select the source again. Audio is sent at the
device's native sample rate and channel count, converted to NDI's planar
Float32 format. A device switch may change either, and NDI carries both with
every frame.

### Source metadata

The source name stays fixed so receivers never lose it. The actual input is
published as NDI metadata instead. It is sent to receivers as they connect
and pushed again to connected receivers whenever it changes:

```xml
<ndi_product long_name="Sendit audio sender" short_name="Sendit"
             manufacturer="Jordan Becker" version="0.3.2" session="default"
             model_name="Sendit" serial=""/>
<sendit_audio_source name="Elgato Wave:3"/>
```

`<ndi_product>` is the standard element the NDI SDK uses to identify the
sending product. NDI has no standard element for "which input is being
captured", so `<sendit_audio_source>` is Sendit-specific. Receivers that
don't know it ignore it, and most receivers don't display connection
metadata at all.

## Receiving the audio

The source name defaults to `Sendit` and can be changed in **Settings → NDI
source** (leave the field empty for the default). NDI always puts the Mac's
network name in front of it, so receivers list it as, for example,
`MY-MAC.LOCAL (Sendit)`. Settings shows the exact name for your Mac.

- **Quick check:** in [NDI Tools](https://ndi.video/tools), open **NDI Studio
  Monitor** (or Video Monitor) and pick the Sendit source. The video area
  stays black because the source is audio-only. You should hear the mic and
  see the audio meters move.
- **OBS Studio:** install [DistroAV](https://github.com/DistroAV/DistroAV/releases)
  and its NDI Runtime, then add an **NDI™ Source** and pick the Sendit entry.
- Any other NDI receiver (vMix, Wirecast, TriCaster, Resolume, TouchDesigner,
  NDI-enabled speakers/decoders, …) picks it up the same way.

### Troubleshooting discovery

- Confirm Sendit is sharing: the menubar icon should show lit radio waves
  and **Share Audio Source** should have a checkmark.
- Keep sender and receiver on the same LAN/subnet. NDI discovery doesn't
  cross VLANs without an [NDI Discovery
  Server](https://docs.ndi.video/tools/discovery-and-registration/ndi-discovery-service).
- Check firewalls on both machines for local-network discovery and media
  traffic.

## Cutting a signed + notarized release

For public GitHub releases (so other people get a silent-launch .app on any
Mac without Gatekeeper warnings), you need a one-time Apple setup:

1. Enroll in the Apple Developer Program ($99/yr).
2. In Xcode → Settings → Accounts, sign in and create a **Developer ID
   Application** certificate. Note your Team ID.
3. Generate an app-specific password at <https://appleid.apple.com> →
   Sign-In and Security → App-Specific Passwords.
4. Store the notarytool credentials in the login keychain:
   ```sh
   TEAM_ID=ABCDE12345 make notary-login
   ```

Then each release:

```sh
# Set MARKETING_VERSION and CURRENT_PROJECT_VERSION in project.yml first.
make gen
TEAM_ID=ABCDE12345 make dist
# produces the signed, notarized, and stapled v<X.Y.Z> artifacts:
#   dist/sendit-v<X.Y.Z>.zip
#   dist/sendit-v<X.Y.Z>.zip.sha256

# The checksum uses only the archive basename, so it verifies from a download
# directory containing both files:
(cd dist && shasum -a 256 -c sendit-v<X.Y.Z>.zip.sha256)

# Upload both files as a DRAFT release v<X.Y.Z> on habovh/ndi-sendit
# (needs the GitHub CLI: brew install gh). Then review and publish the draft
# on GitHub.
make publish
```

### How updates reach users

Sendit checks `https://api.github.com/repos/habovh/ndi-sendit/releases/latest`
once a day (toggle in Settings → Updates) and from **Check for Updates…**.
Drafts and prereleases are ignored, so a release only goes out when you
publish it. An update installs only if all of these hold:

- the release tag (`v<X.Y.Z>`) is newer than the running version
- the asset is named `sendit-v<X.Y.Z>.zip`, and matches
  `sendit-v<X.Y.Z>.zip.sha256` when present
- the app passes `codesign --verify --deep --strict`, has the same bundle
  identifier, and its version equals the tag
- it is signed by the same Developer ID team as the running app (a local
  ad-hoc build accepts any Developer ID team)

`make sign` stops after a clean universal Developer-ID build and strict
signature verification. `make dist` additionally checks the notary keychain
profile, submits a temporary archive, requires an `Accepted` result, staples
and validates the app, and creates the final archive and checksum. It does not
install the app, reset TCC, bundle the NDI runtime, tag or push git, or publish
a GitHub release. Review the artifacts before doing those repository-hosting
steps separately. Set `DEVELOPER_DIR` in the invoking environment when a
specific stable Xcode installation is required.

The ordinary `make build`, `make release`, `make run`, and `make install`
flows do not require release credentials and remain ad-hoc signed for local
development.

## Microphone permission during development

Sendit is ad-hoc signed during local development (`CODE_SIGN_IDENTITY: "-"`).
Every rebuild changes the binary's `cdhash`, and TCC can bind grants to that
hash, so a previous grant may no longer apply to the new build. `make install`
resets the Microphone grant right before launching the new build, so macOS
asks again the first time you click **Share Audio Source**.

If things ever get stuck, reset manually:

```sh
make reset-tcc
open ~/Applications/Sendit.app
```

A Developer ID signature (via `make dist`) makes TCC bind to the Team ID, so
this isn't needed for distributed builds.

## Known limitations

- Live NDI discovery and playback still need validation on representative
  sender/receiver systems. No latency benchmarks are claimed.
- The shutdown watchdog bounds quit time but deliberately avoids unsafe NDI
  destruction/unloading when capture teardown has not completed.
- The dynamic loader trusts NDI libraries found in the documented local SDK
  installation paths. `libndi.dylib` is never bundled with Sendit.

## Architecture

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

- `NDILibrary`: `dlopen`/`dlsym` the NDI SDK at runtime. There's no bridging
  header and no static linking (NDI's license forbids static linking anyway).
- `NDISender`: RAII wrapper around one `NDIlib_send_instance_t`. It sends
  audio only and has video clocking disabled.
- `AudioStreamer`: owns an `AVCaptureSession` + an `NDISender`, and pumps
  input audio into NDI from a dedicated serial queue, and reports listener
  count changes.
- `StreamingController`: `@MainActor` orchestrator published to SwiftUI and
  the status-bar menu.

## NDI® attribution

NDI® is a registered trademark of Vizrt NDI AB. This project is an
independent implementation and is not affiliated with or endorsed by Vizrt
NDI AB. If you distribute this app, include a visible link to
<https://ndi.video> near any NDI-related UI as required by the NDI SDK
License Agreement.

## Credits

Sendit is made by Jordan Becker. It started as a fork of
[ndi-bar](https://github.com/R44VC0RP/ndi-bar) by Ryan Vogel, a menubar NDI
screen sender, and was stripped down and reworked into an audio-only app.

## License

MIT (see LICENSE).
