# The body of `nix run .#test-android-delivery-module` (nix/phone.nix sets sdk, library, tests,
# metricsCddl and systemImage). Boots a headless x86_64 emulator the way logos-sdk-common's
# test-android does (its own adb server, its own AVD; needs /dev/kvm), pushes the x86_64
# library, its contracts and the contract suites to /data/local/tmp/lcn-m26, runs each suite as
# a plain program under adb shell (loopback only), and stops the emulator.
#
# Usage: test-android-delivery-module [DIR]   writes DIR/transcript.txt (default
#                                             build/test-android). Exits 0 when every suite passed.

out=${1:-build/test-android}
mkdir -p "$out"
out=$(cd "$out" && pwd)
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "test-android-delivery-module: /dev/kvm is not usable by $(id -un)" >&2
  exit 1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-m26-android-XXXXXX")
export ANDROID_SDK_ROOT="$sdk/libexec/android-sdk"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export ANDROID_USER_HOME="$work/user"
export ANDROID_AVD_HOME="$work/avd"
mkdir "$ANDROID_USER_HOME" "$ANDROID_AVD_HOME"

# As test-android: a program with none of this shell's descriptors but the standard three, so an
# adb server or an emulator that outlives its command holds no lock of the caller's.
bare() {
  local fd
  for fd in "/proc/$BASHPID/fd"/*; do
    fd=${fd##*/}
    if [ "$fd" -gt 2 ]; then
      exec {fd}>&-
    fi
  done
  exec "$@"
}
adb() { # adb SECONDS ARG...
  (bare timeout --foreground -k 10 "$1" "$ANDROID_SDK_ROOT/platform-tools/adb" "${@:2}") </dev/null
}
unused() { # unused PORT: nothing listens there
  ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

export ADB_LOCAL_TRANSPORT_MAX_PORT=5554
for port in $(shuf -i 20000-29999 -n 20); do
  if unused "$port"; then
    export ANDROID_ADB_SERVER_PORT="$port"
    break
  fi
done

emulator=""
stop() {
  if [ -n "$emulator" ]; then
    adb 20 emu kill >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      kill -0 "$emulator" 2>/dev/null || break
      sleep 1
    done
    kill -9 "$emulator" 2>/dev/null || true
    wait "$emulator" 2>/dev/null || true
  fi
  adb 20 kill-server >/dev/null 2>&1 || true
  cp "$work/emulator.log" "$out/emulator.log" 2>/dev/null || true
  rm -rf "$work"
}
trap stop EXIT

adb 60 start-server >"$work/adb.log" 2>&1 || {
  cat "$work/adb.log" >&2
  exit 1
}

for half in $(shuf -i 2793-2840); do
  port=$((2 * half))
  if unused "$port" && unused "$((port + 1))"; then
    break
  fi
done
export ANDROID_SERIAL="emulator-$port"
echo no | "$sdk/bin/avdmanager" create avd --force -n lcn-m26 -k "$systemImage" \
  -p "$ANDROID_AVD_HOME/lcn-m26.avd" >/dev/null
echo "test-android-delivery-module: booting $systemImage on $ANDROID_SERIAL" >&2
bare "$ANDROID_SDK_ROOT/emulator/emulator" -avd lcn-m26 -port "$port" -memory 4096 -no-window \
  -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -accel on \
  </dev/null >"$work/emulator.log" 2>&1 &
emulator=$!
end=$((SECONDS + 300))
until [ "$(adb 20 shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do
  if ! kill -0 "$emulator" 2>/dev/null || [ "$SECONDS" -gt "$end" ]; then
    echo "test-android-delivery-module: $ANDROID_SERIAL did not boot; the end of its log:" >&2
    tail -20 "$work/emulator.log" >&2
    exit 1
  fi
  sleep 2
done
echo "test-android-delivery-module: booted" >&2

dest=/data/local/tmp/lcn-m26
# Runs a command on the device and prints its exit status as the last line.
on_device() { # on_device SECONDS COMMAND
  adb "$1" shell "$2; echo LCN_EXIT=\$?" 2>&1 | tr -d '\r'
}
status_of() { sed -n 's/^LCN_EXIT=\([0-9]*\)$/\1/p' | tail -1; }

failed=0
run() {
  echo "== the emulator"
  on_device 30 "getprop ro.build.version.release; getprop ro.build.version.sdk; getprop ro.product.cpu.abi; uname -m; id"
  echo "== the files"
  on_device 30 "rm -rf $dest; mkdir -p $dest/lib $dest/cddl $dest/bin $dest/tmp"
  adb 300 push "$library/lib/liblogos_delivery_module.so" "$dest/lib/" | tail -1
  adb 60 push "$library/delivery_module.cddl" "$library/delivery_module_configuration.cddl" \
    "$dest/cddl/" | tail -1
  adb 60 push "$metricsCddl" "$dest/cddl/lcn_metrics_source.cddl" | tail -1
  adb 300 push "$tests/bin/." "$dest/bin/" | tail -1
  on_device 30 "ls -l $dest/lib $dest/bin"
  for b in "$tests"/bin/*; do
    name=$(basename "$b")
    echo "=== $name"
    on_device 30 "rm -rf $dest/tmp; mkdir $dest/tmp" >/dev/null
    local began=$SECONDS
    on_device 1200 "cd $dest && HOME=$dest TMPDIR=$dest/tmp UNITTEST2_OUTPUT_LVL=VERBOSE \
DELIVERY_LIBRARY=$dest/lib/liblogos_delivery_module.so \
DELIVERY_CONTRACT=$dest/cddl/delivery_module.cddl \
DELIVERY_METRICS_SOURCE_CONTRACT=$dest/cddl/lcn_metrics_source.cddl \
$dest/bin/$name" | tee "$work/$name.log"
    status=$(status_of <"$work/$name.log")
    echo "--- $name: exit ${status:-none}, $((SECONDS - began)) s, \
$(grep -c '\[OK[[:space:]]*\]' "$work/$name.log" || true) OK, \
$(grep -c '\[FAILED[[:space:]]*\]' "$work/$name.log" || true) FAILED, \
$(grep -c '\[SKIPPED[[:space:]]*\]' "$work/$name.log" || true) SKIPPED"
    [ "${status:-1}" = 0 ] || failed=1
  done
  echo "== the crash buffer (none expected)"
  adb 30 logcat -d -b crash 2>&1 | tr -d '\r' | tail -40
  on_device 30 "rm -rf $dest" >/dev/null
  if [ "$failed" = 0 ]; then
    echo "TEST_ANDROID_DELIVERY_OK"
  else
    echo "TEST_ANDROID_DELIVERY_FAILED"
  fi
}
# `run` runs in the pipeline's subshell: its verdict is the transcript's last line.
run 2>&1 | tee "$out/transcript.txt"
grep -q '^TEST_ANDROID_DELIVERY_OK$' "$out/transcript.txt"
