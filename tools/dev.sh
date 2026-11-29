#!/bin/sh
# Runs TECHO5 Panel on an Android emulator for development, and pushes new builds to it without
# restarting the emulator. docs/dev-emulator.md has the walkthrough. Run inside `nix develop` (this
# repo's flake.nix), or with ANDROID_SDK_ROOT, a JDK and Go set up by hand.
#
#   tools/dev.sh start [WxH] [dpi]   create the emulator (first time) and boot it; size only on creation
#   tools/dev.sh stop                shut the emulator down
#   tools/dev.sh app                 debug build of the APK (echod included), install it, start it
#   tools/dev.sh echod               build echod alone and swap it into the installed app (seconds)
#   tools/dev.sh size WxH [dpi]      change the screen size on the running emulator
#   tools/dev.sh size reset          back to the emulator's own size
#   tools/dev.sh restart             restart echod (it picks up a new screen size this way)
#   tools/dev.sh ha                  expose the ESPHome API (port 6053) on this machine's network
#   tools/dev.sh log                 follow the app's and echod's log
#   tools/dev.sh shell               a root shell on the emulator
#   tools/dev.sh wipe                delete the emulator (its data and the app's setup go with it)
#
# Settings, from the environment:
#   TECHO5      the techo5 checkout (default ../techo5)
#   DEV_KEY_DIR where the dev signing key and its password go (default ~/.config/techo5-panel)
#   AVD_NAME    the emulator's name (default techo5-panel)
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
techo5=${TECHO5:-$here/../techo5}
dev=$here/build/dev
pkg=app.techo5.panel
avd=${AVD_NAME:-techo5-panel}
key_dir=${DEV_KEY_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/techo5-panel}
sdk=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}
abi=${DEV_ABI:-arm64-v8a}
# The ESPHome API port echod serves (layout.Port in techo5), and where adb forwards it on this host.
api_port=6053
fwd_port=16053

export ANDROID_AVD_HOME="$dev/avd"
# Go: whatever techo5's echod/go.mod asks for (go fetches a newer one when it must), not build-apk.sh's
# pin, which trails techo5's main. A dev build isn't released, so being off CI's Go only costs a warning.
export GOTOOLCHAIN="${GOTOOLCHAIN:-auto}"

die() {
	echo "dev: $*" >&2
	exit 1
}

[ -n "$sdk" ] && [ -d "$sdk" ] || die "no Android SDK (run inside \`nix develop\`, or set ANDROID_SDK_ROOT)"
command -v adb >/dev/null 2>&1 || PATH=$sdk/platform-tools:$PATH
command -v emulator >/dev/null 2>&1 || PATH=$sdk/emulator:$PATH

running() {
	adb get-state >/dev/null 2>&1
}

need_device() {
	running || die "no emulator running (tools/dev.sh start)"
}

# Root, for writing into the app's library folder. The AOSP image allows it; adb restarts as root.
need_root() {
	need_device
	if [ "$(adb shell id -u | tr -d '\r')" != 0 ]; then
		adb root >/dev/null
		adb wait-for-device
	fi
}

valid_size() {
	case "$1" in
	*[!0-9x]* | x* | *x | *x*x*) return 1 ;;
	*x*) return 0 ;;
	esac
	return 1
}

create_avd() {
	size=${1:-1280x800}
	dpi=${2:-213}
	valid_size "$size" || die "size has to be WxH, like 1280x800"
	w=${size%x*} h=${size#*x}
	img=system-images/android-34/default/$abi
	[ -d "$sdk/$img" ] || die "no system image at $sdk/$img"
	case "$abi" in arm64-v8a) arch=arm64 ;; *) arch=$abi ;; esac
	mkdir -p "$ANDROID_AVD_HOME/$avd.avd"
	cat > "$ANDROID_AVD_HOME/$avd.ini" <<EOF
avd.ini.encoding=UTF-8
path=$ANDROID_AVD_HOME/$avd.avd
target=android-34
EOF
	cat > "$ANDROID_AVD_HOME/$avd.avd/config.ini" <<EOF
avd.ini.encoding=UTF-8
AvdId=$avd
avd.ini.displayname=TECHO5 Panel
PlayStore.enabled=false
abi.type=$abi
hw.cpu.arch=$arch
hw.cpu.ncore=4
hw.ramSize=3072
image.sysdir.1=$img/
tag.id=default
tag.display=Default Android System Image
hw.lcd.width=$w
hw.lcd.height=$h
hw.lcd.density=$dpi
hw.initialOrientation=landscape
hw.keyboard=yes
hw.audioInput=yes
hw.audioOutput=yes
hw.camera.back=none
hw.camera.front=emulated
hw.gpu.enabled=yes
hw.gpu.mode=host
disk.dataPartition.size=6G
showDeviceFrame=no
EOF
	echo "dev: created emulator $avd, ${w}x${h} at $dpi dpi"
}

cmd_start() {
	if running; then
		echo "dev: an emulator is already running"
		return
	fi
	if [ ! -f "$ANDROID_AVD_HOME/$avd.avd/config.ini" ]; then
		create_avd "$@"
	elif [ $# -gt 0 ]; then
		echo "dev: $avd exists already, so its size stays; use tools/dev.sh size, or wipe and start again" >&2
	fi
	mkdir -p "$dev"
	# -allow-host-audio lets the emulator's microphone hear this machine's (macOS asks the first time).
	nohup emulator -avd "$avd" -allow-host-audio -no-boot-anim -netdelay none -netspeed full \
		> "$dev/emulator.log" 2>&1 &
	echo "dev: booting (log in build/dev/emulator.log)"
	adb wait-for-device
	until [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do sleep 1; done
	# Keep the screen on while plugged in, as a wall panel is.
	adb shell svc power stayon true
	need_root
	echo "dev: booted"
}

cmd_stop() {
	running || return 0
	adb emu kill >/dev/null
	echo "dev: stopped"
}

cmd_wipe() {
	cmd_stop
	rm -rf "$ANDROID_AVD_HOME/$avd.avd" "$ANDROID_AVD_HOME/$avd.ini"
	echo "dev: deleted $avd"
}

# A signing key for dev builds, made once, outside the repository as build-apk.sh insists.
dev_key() {
	ks=$key_dir/dev.keystore
	pass=$key_dir/dev.pass
	if [ ! -f "$ks" ]; then
		mkdir -p "$key_dir"
		chmod 700 "$key_dir"
		(umask 077 && od -An -N24 -tx1 /dev/urandom | tr -d ' \n' > "$pass")
		keytool -genkeypair -keystore "$ks" -storetype PKCS12 -alias panel -keyalg RSA -keysize 2048 \
			-validity 10000 -dname "CN=TECHO5 Panel (dev)" -storepass:file "$pass" -keypass:file "$pass" \
			>/dev/null
		echo "dev: made a dev signing key in $key_dir"
	fi
	export KEYSTORE="$ks" KEYSTORE_PASS_FILE="$pass"
}

# The wake word models alone, with techo5's fetch-inputs.py's own pinned list and checksums (that script
# run whole also fetches the Echos' Alpine inputs, which the panel doesn't need).
fetch_models() {
	echo "dev: fetching the wake word models into build/dev/models"
	mkdir -p "$dev/models"
	python3 -I - "$techo5/tools/fetch-inputs.py" "$dev/models" <<'EOF'
import importlib.util, json, os, sys
script, out = sys.argv[1], sys.argv[2]
sys.path.insert(0, os.path.dirname(script))
spec = importlib.util.spec_from_file_location('fetch_inputs', script)
f = importlib.util.module_from_spec(spec)
spec.loader.exec_module(f)
for m in f.MODELS:
    for ext in ('tflite', 'json'):
        name = '%s.%s' % (m, ext)
        f.download_checked('%s/%s' % (f.MODELS_REPO, name), os.path.join(out, name), f.MODEL_SHA256[name])
for m, (path, phrase) in f.EXTRA_MODELS.items():
    name = '%s.tflite' % m
    f.download_checked('%s/%s' % (f.EXTRA_MODELS_REPO, path), os.path.join(out, name), f.MODEL_SHA256[name])
    with open(os.path.join(out, '%s.json' % m), 'w') as js:
        json.dump({'wake_word': phrase, 'model': name, 'trained_languages': ['en']}, js, indent=2)
EOF
}

cmd_app() {
	need_device
	dev_key
	if [ -z "${MODELS:-}" ] && [ ! -d "$techo5/inputs/models" ]; then
		[ -f "$dev/models/home_assistant.json" ] || fetch_models
		export MODELS="$dev/models"
	fi
	DEBUG=1 PANEL_UPDATE_URL=none sh "$here/tools/build-apk.sh" "$techo5"
	# -r keeps the app's data (echod's setup and its pairing with Home Assistant). Not incremental:
	# an incremental install's files are read-only even to root, and tools/dev.sh echod writes there.
	if ! adb install -r -g --no-incremental "$here/build/techo5-panel.apk"; then
		die "install failed; an APK signed with another key is installed? adb uninstall $pkg (loses its setup)"
	fi
	adb shell am start -n "$pkg/.MainActivity" >/dev/null
	echo "dev: installed and started $(cat "$here/build/version-name")"
}

# The installed echod: the app runs lib/<abi>/libechod.so from its native library folder.
installed_echod() {
	dir=$(adb shell pm path "$pkg" | tr -d '\r' | sed -n 's#^package:\(.*\)/base.apk$#\1#p' | head -1)
	[ -n "$dir" ] || die "$pkg is not installed (tools/dev.sh app)"
	case "$abi" in arm64-v8a) libabi=arm64 ;; armeabi-v7a) libabi=arm ;; *) libabi=$abi ;; esac
	echo "$dir/lib/$libabi/libechod.so"
}

kill_echod() {
	# The app's supervisor starts it again about two seconds later, with a new screen connection.
	adb shell "pkill -f libechod.so" || true
}

cmd_echod() {
	need_root
	[ -d "$techo5/echod" ] || die "$techo5 is not a techo5 checkout; set TECHO5"
	case "$abi" in
	arm64-v8a) goarch=arm64 goarm="" triple=aarch64-linux-android ;;
	armeabi-v7a) goarch=arm goarm=7 triple=armv7a-linux-androideabi ;;
	*) die "echod push for $abi is not supported" ;;
	esac
	# The same build as build-apk.sh's debug one, for this ABI only.
	ndk=$(ls -d "$sdk"/ndk/* | sort -V | tail -1)
	cc=$(ls "$ndk"/toolchains/llvm/prebuilt/*/bin/${triple}26-clang | head -1)
	name=$(adb shell dumpsys package "$pkg" | tr -d '\r' | sed -n 's/^ *versionName=//p' | head -1)
	mkdir -p "$dev"
	echo "dev: building echod for $abi"
	(cd "$techo5/echod" && GOOS=android GOARCH=$goarch GOARM=$goarm CGO_ENABLED=1 CC="$cc" \
		go build -tags panel,panel_debug -trimpath \
		-ldflags "-s -w -X github.com/HuskerMinion/techo5/echod/internal/layout.Version=v${name:-0.0.0}-dev" \
		-o "$dev/libechod.so" ./cmd/echod)
	target=$(installed_echod)
	adb push "$dev/libechod.so" /data/local/tmp/libechod.so >/dev/null
	# A new name, then a rename over the old: the running binary's file can't be written in place.
	adb shell "set -e
		cp /data/local/tmp/libechod.so '$target.new'
		chown \$(stat -c %u:%g '$target') '$target.new'
		chmod 755 '$target.new'
		mv '$target.new' '$target'
		restorecon '$target' >/dev/null 2>&1
		rm /data/local/tmp/libechod.so"
	kill_echod
	echo "dev: echod swapped in; the app restarts it in a couple of seconds (an app install puts the APK's back)"
}

cmd_size() {
	need_device
	[ $# -ge 1 ] || die "usage: tools/dev.sh size WxH [dpi] | reset"
	if [ "$1" = reset ]; then
		adb shell wm size reset
		adb shell wm density reset
	else
		valid_size "$1" || die "size has to be WxH, like 1920x1200"
		adb shell wm size "$1"
		[ $# -ge 2 ] && adb shell wm density "$2"
	fi
	adb shell wm size | tr -d '\r'
	# echod learns the canvas size only in the screen link's hello, so it has to reconnect.
	kill_echod
	echo "dev: echod restarting with the new size (the app caps the canvas at 1280 wide)"
}

cmd_restart() {
	need_device
	kill_echod
	echo "dev: echod restarting"
}

cmd_ha() {
	need_device
	command -v socat >/dev/null 2>&1 || die "no socat (it's in the nix shell)"
	# adb only listens on localhost, so socat takes the port on every interface and passes it on.
	adb forward "tcp:$fwd_port" "tcp:$api_port" >/dev/null
  if [ -z $ip ]; then
    ip=$(ipconfig getifaddr en0 2>/dev/null || hostname -I 2>/dev/null | cut -d' ' -f1 || true)
  fi
	echo "dev: in Home Assistant add ESPHome at ${ip:-this machine}, port $api_port (Ctrl-C to stop)"
	exec socat "TCP-LISTEN:$api_port,fork,reuseaddr" "TCP:127.0.0.1:$fwd_port"
}

cmd_log() {
	need_device
	exec adb logcat -v time -s techo5 techo5-panel techo5-out AndroidRuntime
}

cmd_shell() {
	need_root
	exec adb shell
}

[ $# -ge 1 ] || { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
c=$1
shift
case "$c" in
start | stop | wipe | app | echod | size | restart | ha | log | shell) "cmd_$c" "$@" ;;
*) die "unknown command $c (tools/dev.sh with no arguments lists them)" ;;
esac
