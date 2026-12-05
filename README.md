<p align="center">
  <img src="docs/sendit-icon.png" width="160" alt="Sendit app icon: a radio tower broadcasting waves">
</p>

# Sendit for NDI®

**Share any audio input on your Mac with every NDI® receiver on your
network.** Sendit is a small menu bar app: pick a microphone, an audio
interface or a virtual audio device, click **Share Audio Source**, and it
shows up as an audio-only NDI source in OBS, vMix, NDI Studio Monitor, NDI
decoders and any other NDI receiver on your network.

No cables to run, no virtual audio drivers, no extra apps to configure.

## What it does

- **Shares one audio input over NDI.** Choose any input macOS sees: built-in
  mic, USB microphones and interfaces, AirPods, your iPhone, or virtual
  devices like Loopback and BlackHole.
- **Opens the input only while someone listens.** The source stays visible on
  the network, but the microphone only turns on, orange indicator included,
  while at least one receiver is connected.
- **Can be always available.** Open it at login and start sharing
  automatically, so the source is there whenever you need it.
- **Switches inputs without dropping receivers.** Change the input while
  sharing and connected receivers stay connected.
- **Shows who's listening.** The menu bar shows how many receivers are
  connected, and the icon animates while audio is flowing.
- **Keeps itself up to date** from GitHub releases.
- **Asks for one permission only:** microphone access.

## Who it's for

- **Streamers and video producers** who want a Mac's microphone in OBS, vMix
  or Wirecast running on another machine.
- **Multi-computer streaming setups** where one microphone has to be both the
  stream mic and the in-game voice chat mic. Plug it into the Mac running
  Sendit, and pick it up on the other computers: as an NDI source in OBS on
  the streaming machine, and as a regular audio input on the gaming machine
  through NDI Tools' NDI Virtual Input.
- **Studios and venues** that need a talkback or room mic on the NDI network,
  with no extra hardware.
- **Anyone with a good mic on one Mac** who wants to use it from other
  devices on the same network.

## Is Sendit the right tool?

Sendit is deliberately small: one audio input, shared over NDI, from a menu
bar app you set up once and forget. It has no mixer, no routing and no
video, and it stays out of the way until someone listens. If you need more
than that, these projects may suit you better:

- **[ndi-bar](https://github.com/R44VC0RP/ndi-bar)** by Ryan Vogel, the
  project Sendit started from. A macOS menu bar NDI sender for **displays**,
  with system audio, microphone and a camera source. Pick it if you also want
  to share your screen or video over NDI.
- **[micbridge](https://github.com/dieterpl/micbridge)** by dieterpl. Sends a
  microphone from one computer to another, where it shows up as a regular
  microphone input (through a virtual audio cable on Windows). It runs on
  macOS, Windows and Linux, doesn't use NDI, has level meters, gain and a
  command-line tool, and works across networks such as Tailscale. Pick it if
  the receiving computer isn't an NDI receiver.

## Monitorit, the listening side

<img src="docs/monitorit-icon.png" width="96" align="right" alt="Monitorit app icon: headphones receiving waves">

**Monitorit** is Sendit's sister app: a menu bar app that **plays the audio of
an NDI source** on your Mac. Pick a source from the menu, click **Listen**, and
it plays through your speakers, headphones or any output device, with its own
volume slider, mute and level meter. It keeps listening across restarts and
picks the source back up when it reappears on the network.

Use it to hear a Sendit microphone on another Mac, monitor a studio feed, or
listen to any NDI source without opening a full video app. It doesn't need
microphone access. Monitorit is installed the same way as Sendit, from the
same releases.

## Install

1. **Download the latest release** from
   [GitHub Releases](https://github.com/habovh/ndi-sendit-monitorit/releases/latest).
   Every release contains both apps: download `sendit-v<version>.zip` (and
   `monitorit-v<version>.zip` if you want Monitorit too).
2. **Unzip it and move Sendit.app to your Applications folder**, then open it.
   Releases are signed with a Developer ID and notarized by Apple, so it
   opens without warnings.

Nothing else to install: both apps include the NDI runtime (from 1.0.1 on).

Requires **macOS 14 Sonoma or later**. Sendit checks for updates once a week
and can install them for you; choose how often (or never) in **Settings →
Updates**. Sendit and Monitorit share one version number, so a new release
updates both, even when only one of them changed.

## Getting started

On first launch a short welcome window checks the NDI runtime, offers to
grant microphone access right away, and lets you turn on the always-on
options. You can skip it and do all of this later.

1. Click the Sendit icon in the menu bar.
2. Pick an input under **Audio Source** (or keep **System Default**).
3. Click **Share Audio Source**.

The source is announced as **Sendit**. Change it in **Settings → NDI source**,
which also shows the exact name receivers will display: NDI puts your Mac's
network name in front, for example `MY-MAC.LOCAL (Sendit)`.

### Listening on another device

- **Quick check:** open **NDI Studio Monitor** or **NDI Video Monitor** from
  [NDI Tools](https://ndi.video/tools/) and pick the Sendit source. The
  picture stays black because the source is audio-only, but you should hear
  the input and see the audio meters move.
- **Another Mac:** install [Monitorit](#monitorit-the-listening-side), pick
  the Sendit source and click **Listen**.
- **OBS Studio:** install [DistroAV](https://github.com/DistroAV/DistroAV/releases)
  and its NDI runtime, then add an **NDI™ Source** and pick Sendit.
- **Anything else that receives NDI** (vMix, Wirecast, TriCaster, Resolume,
  TouchDesigner, NDI audio decoders and speakers…) finds it the same way.

### Always on, privately

For a set-and-forget setup, turn on **Open at login** and **Start sharing when
Sendit opens** in **Settings → General**.

**Open input only while someone is listening** (Settings → Audio source) is
on by default: the input opens when the first receiver connects and closes a
few seconds after the last one leaves. The menu shows **Standby** or
**Input open** under **Share Audio Source**. The first moment of audio after a
receiver connects can be cut while the input opens; turn the option off if
you'd rather keep the input open the whole time you're sharing.

### The menu bar icon

The radio waves are lit while the source is shared, and animate while at least
one receiver is connected. The number next to them is NDI's connection count.
A warning triangle means the NDI runtime didn't load.

## Troubleshooting

- **Updating fails with "The folder containing Sendit.app is not
  writable".** Versions before 1.0.2 can't update when macOS runs the app
  from a temporary read-only copy, which happens when a downloaded app
  wasn't moved on its own with Finder. Quit the app, download the latest
  release, and drag the app alone into Applications, replacing the old one.
  Later updates install by themselves.
- **The source doesn't show up on the receiver.** Make sure **Share Audio
  Source** is checked in the menu. Keep both devices on the same network and
  subnet: NDI discovery doesn't cross VLANs without an
  [NDI Discovery Server](https://docs.ndi.video/tools/discovery-and-registration/ndi-discovery-service).
  Check that firewalls on both machines allow local network traffic.
- **The listener count looks too high.** It counts NDI connections, not apps
  or people, and some receivers open several: one NDI Video Monitor window
  counts as 2. Monitoring tools that briefly preview a source count too.
- **No sound, or "Microphone access denied".** Open the menu and choose
  **Open Privacy Settings…**, then turn Sendit on under Privacy & Security →
  Microphone.
- **"NDI runtime not found".** The runtime ships inside the app, so this
  means the app is damaged: download it again from
  [GitHub Releases](https://github.com/habovh/ndi-sendit-monitorit/releases/latest).
  Installing the [NDI SDK for Apple](https://ndi.video/sdk) also works; then
  click **Check Again** in the welcome window (Settings → General → Show
  Welcome Guide…) or relaunch Sendit.

## Privacy

Sendit only uses **microphone access**, macOS's permission for any audio
input. It doesn't use Screen Recording, Camera or any other permission. Audio
is only sent over NDI on your local network; Sendit has no accounts,
analytics or servers. Its only internet access is the update check against
GitHub (weekly by default), which you can make less frequent or turn off.

## For receivers and integrators

- The source is audio-only. Audio goes out at the input's native sample rate
  and channel count as planar 32-bit float. Switching inputs can change
  either; NDI sends both with every frame.
- Sendit attaches NDI metadata identifying the app and the current input. It
  goes to receivers when they connect and again whenever the input changes:

  ```xml
  <ndi_product long_name="Sendit audio sender" short_name="Sendit"
               manufacturer="Jordan Becker" version="…" session="default"
               model_name="Sendit" serial=""/>
  <sendit_audio_source name="Elgato Wave:3"/>
  ```

  `<ndi_product>` is the NDI SDK's standard product element.
  `<sendit_audio_source>` is Sendit's own, since NDI has no standard element
  for the captured input.

## Building from source

See [CONTRIBUTING.md](CONTRIBUTING.md) for building, debugging, the
architecture and how releases are made.

## NDI® attribution

NDI® is a registered trademark of Vizrt NDI AB. Sendit is independent
software and is not affiliated with or endorsed by Vizrt NDI AB. Learn more
about NDI at <https://ndi.video>.

Sendit and Monitorit include the NDI runtime (`libndi.dylib`, © Vizrt NDI
AB), unmodified, from the NDI SDK for Apple. The runtime is not covered by
the MIT license: it comes under the terms in
[LICENSE-NDI-RUNTIME.txt](LICENSE-NDI-RUNTIME.txt), which you accept by
using the apps. NDI's third-party notices are in each app (Settings → NDI).

## Credits

Sendit is made by Jordan Becker. It started as a fork of
[ndi-bar](https://github.com/R44VC0RP/ndi-bar) by Ryan Vogel, a menu bar NDI
screen sender, and was reworked into an audio-only app. Thanks also to
[micbridge](https://github.com/dieterpl/micbridge) by dieterpl, which tackles
the same "use this mic from another computer" problem without NDI.

## License

MIT, see [LICENSE](LICENSE).
