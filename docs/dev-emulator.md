# Developing on an emulator

`tools/dev.sh` runs the real APK on an Android emulator, so you can work on the app and on `echod`
without a tablet. It is made for Apple Silicon Macs (an arm64 emulator, so it runs at full speed), and
works on Linux too. You can push a new app or a new `echod` and change the screen size without
restarting the emulator.

## Setup

Everything comes from this repo's `flake.nix`: the Android SDK (platform 34, build-tools 34, the
pinned NDK, the emulator and an API 34 AOSP image), JDK 17, Go and socat. It all goes in the
Nix store, and nothing is installed system-wide. The flake accepts the Android SDK licence for you.

```
nix develop
```

The APK carries the wake word models. The first `tools/dev.sh app` fetches them into `build/dev/models`
with techo5's `tools/fetch-inputs.py` (its pinned list and checksums, models only). A checkout with
`inputs/models` already, or `MODELS`, is used instead.

`tools/dev.sh` takes techo5 from `../techo5`. Set `TECHO5` to use another checkout.

## Day to day

```
tools/dev.sh start            # first run makes the emulator, 1280x800 at 213 dpi (a Fire HD 8)
tools/dev.sh app              # debug build, install, start
tools/dev.sh log              # the app's and echod's log
```

To set the emulator's size when it is created, use `tools/dev.sh start 2000x1200 240`. A size given to
an emulator that already exists is ignored. Use `size` below instead, or `wipe` and start again.

| Change | Command | What happens |
|---|---|---|
| App (Java, resources, or both) | `tools/dev.sh app` | Full debug build with `echod` included, `adb install -r`. The app's data stays: echod's setup and its Home Assistant pairing survive. |
| echod only | `tools/dev.sh echod` | Builds `echod` for the emulator's ABI alone (`panel,panel_debug` tags), copies it over the installed `libechod.so` as root, and kills the running one. The app's supervisor starts the new one about two seconds later. The next `app` install puts the APK's own `echod` back. |
| Screen size | `tools/dev.sh size 1920x1200 [dpi]` | `wm size` (and `wm density`) on the running emulator, then an echod restart so the screen link sends the new size in its hello. `tools/dev.sh size reset` goes back. |
| Restart echod | `tools/dev.sh restart` | Kills echod, and the app starts it again. |

The app's supervisor waits longer after each echod exit that follows a short run: 2s, then 4s, 8s, up to
a minute. It goes back to 2s once echod has run for a minute. So several quick pushes or size changes
in a row take longer to come back each time. `tools/dev.sh log` shows when it starts.

`tools/dev.sh app` installs with `--no-incremental`, because files from an incremental install are
read-only even to root, and `echod` needs to write over one. It builds with the Go that techo5's
`echod/go.mod` asks for (`GOTOOLCHAIN=auto`), not `build-apk.sh`'s pinned one, which can trail
techo5's main. So `build-apk.sh` prints its mismatch warning, which is expected for a dev build.

The app scales any screen wider than 1280 down to 1280 wide before it tells echod the canvas size
(`ScreenLink.canvasSize`). So a 1920x1200 screen gives echod a 1280x800 canvas, drawn scaled up. echod
itself takes sides from 240 to 1920.

The emulator window's own size does not follow `wm size`, so a different shape shows letterboxed.
For a window that matches, make the emulator at that size (`wipe`, then `start WxH dpi`).

## Home Assistant

The emulator sits behind its own NAT, so Home Assistant can neither discover it nor reach it
directly. To expose it:

```
tools/dev.sh ha
```

This forwards the ESPHome API, port 6053, to this machine on every interface, and keeps running
until Ctrl-C. In Home Assistant, add the ESPHome integration by this machine's address (the command
prints it) and port 6053. The setup screen shows the emulator's own address (10.0.2.15), which Home
Assistant cannot reach, so use the Mac's. macOS may ask whether socat may accept connections.

## Audio

The emulator's speaker plays through the Mac. Its microphone hears the Mac's microphone because
`start` passes `-allow-host-audio`. macOS asks for permission the first time. If wake words are not
heard, check that **Virtual microphone uses host audio input** is on in the emulator's
Extended controls (⋯ > Microphone).

## Other commands

| Command | |
|---|---|
| `tools/dev.sh shell` | A root shell on the emulator. The app's files are in `/data/data/app.techo5.panel/files`, echod's `HOME`. |
| `tools/dev.sh stop` | Shuts the emulator down. Its data is kept. |
| `tools/dev.sh wipe` | Deletes the emulator and everything on it. |

The emulator lives in `build/dev/avd`, its log is in `build/dev/emulator.log`, and the dev signing key
is in `~/.config/techo5-panel` (`DEV_KEY_DIR`), outside the repo as `build-apk.sh` requires. A dev
build cannot update a release install or the other way round, because the two are signed with
different keys. `adb uninstall app.techo5.panel` first, which loses its setup.

## What it doesn't cover

- Bluetooth: the emulator has no Bluetooth adapter to scan with.
- The camera is the emulator's virtual one.
- Being the home app, boot start and updates work but are not what this is for. Dev builds do not
  update themselves (`PANEL_UPDATE_URL=none`).
