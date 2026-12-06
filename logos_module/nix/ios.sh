# The body of `nix run .#ios-delivery-module` (nix/phone.nix sets sources, sdkNim, sdkCommon,
# metricsCddl, deps, suites, modes and refuse). Needs Xcode with an iOS simulator runtime.
#
# 1. delivery_module as LogosDeliveryModule.framework for arm64 iOS devices and for the arm64
#    simulator (iOS 15.0), as core's build-ios-runtime builds its framework; Leopard-RS gets
#    upstream's iOS cmake flags (the Makefile's IOS_NIM_PARAMS), SQLite no loadable extensions
#    (their dlopen and dlsym are on G900's list; G942). Each: the RLN stubs' checks
#    (G532), BoringSSL's hooks on Mach-O (G939: reported, none expected), M1.6's audit (G910).
# 2. The contract suites for the simulator under the desktop's host modes, and once for a device
#    (built and checked, not run).
# 3. A simulator of its own from the newest iOS runtime installed; each simulator suite runs in
#    it (`simctl spawn`) against the simulator framework; the simulator is deleted.
#
# Usage: ios-delivery-module [DIR]   writes DIR/iphoneos/ and DIR/iphonesimulator/ (each the
#                                    framework, its export list and contracts) and
#                                    DIR/transcript.txt (default build/ios). Exits 0 when both
#                                    frameworks passed their checks and every suite passed.

out=${1:-build/ios}
mkdir -p "$out"
out=$(cd "$out" && pwd)
minIos=15.0 # [IMPL] the oldest iOS the binaries target, as core's frameworks and test-ios

# Xcode's tools only, the Xcode xcode-select names (as core's build-ios-runtime).
unset DEVELOPER_DIR SDKROOT MACOSX_DEPLOYMENT_TARGET
xcrun=/usr/bin/xcrun
if ! simSdk=$("$xcrun" --sdk iphonesimulator --show-sdk-path 2>/dev/null) ||
  ! devSdk=$("$xcrun" --sdk iphoneos --show-sdk-path 2>/dev/null) ||
  ! clang=$("$xcrun" --sdk iphoneos -f clang 2>/dev/null); then
  echo "ios-delivery-module: no iOS SDK; install Xcode and select it with xcode-select" >&2
  exit 1
fi
toolchain=$(dirname "$clang")
# Nim compiles C++ with the `clang++` on PATH: Xcode's, not a Nix wrapper.
export PATH="$toolchain:$PATH"
export CC="$toolchain/clang" CXX="$toolchain/clang++"
nm_() { "$xcrun" nm "$@"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-m26-ios-XXXXXX")
# `run` runs in the tee pipeline below, a subshell, so the simulator it creates is known here
# only through $work/udid.
cleanup() {
  local udid=""
  [ ! -s "$work/udid" ] || udid=$(cat "$work/udid")
  if [ -n "$udid" ]; then
    "$xcrun" simctl shutdown "$udid" >/dev/null 2>&1 || true
    "$xcrun" simctl delete "$udid" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# The sources, with nimble.paths naming the locked dependencies the way `nimble setup -l`
# would, then the repository and the two SDKs (as the flake's extraPaths).
cp -R "$sources" "$work/repo"
chmod -R u+w "$work/repo"
{
  echo '--noNimblePath'
  while read -r src; do
    srcDir=$(sed -nE 's/^[[:space:]]*srcDir[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' \
      "$src"/*.nimble | head -1)
    echo "--path:\"$src${srcDir:+/$srcDir}\""
  done <<<"$deps"
  echo "--path:\"$work/repo\""
  echo "--path:\"$sdkNim\""
  echo "--path:\"$sdkCommon\""
} >"$work/repo/nimble.paths"
exportsList=$work/repo/logos_module/generated/delivery_module_kit.exports
stubsC=$work/repo/logos_delivery/waku/rln/rln_evm/rln_stubs.c

ok=1
framework() { # framework SDK SDKPATH TARGET AUDIT-PLATFORM PLIST-PLATFORM
  local sdk=$1 sdkPath=$2 target=$3 dir=$out/$1
  local fw=$dir/LogosDeliveryModule.framework
  local bin=$fw/LogosDeliveryModule
  echo "== LogosDeliveryModule.framework for $sdk ($target)"
  rm -rf "$dir"
  mkdir -p "$fw"
  local leopard="-DCMAKE_BUILD_TYPE=Release -DENABLE_OPENMP=off -DCOMPILER_SUPPORTS_MARCH_NATIVE=FALSE"
  leopard+=" -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=$sdkPath -DCMAKE_OSX_ARCHITECTURES=arm64"
  leopard+=" -DCMAKE_OSX_DEPLOYMENT_TARGET=$minIos -DCMAKE_C_COMPILER=$CC -DCMAKE_CXX_COMPILER=$CXX"
  local began=$SECONDS
  if ! (cd "$work/repo" && nim c --hints:off --mm:refc -d:release \
    -d:noSignalHandler -d:git_version=afdfc7e5 \
    --import:logos_sdk_common/base/hostsignals \
    --os:ios --cpu:arm64 --cc:clang --nimcache:"$work/nc-$sdk" \
    --passC:"-target $target -isysroot $sdkPath" --passL:"-target $target -isysroot $sdkPath" \
    --passL:-Wl,-install_name,@rpath/LogosDeliveryModule.framework/LogosDeliveryModule \
    --passL:-Wl,-exported_symbols_list,logos_module/generated/delivery_module_kit.exports \
    --passL:-lc++ --passC:-DSQLITE_OMIT_LOAD_EXTENSION \
    "-d:LeopardCmakeFlags=$leopard" \
    --app:lib --nimMainPrefix:liblogos_delivery_module \
    -o:"$bin" logos_module/src/delivery_module.nim </dev/null); then
    echo "FAIL: the $sdk build"
    ok=0
    return
  fi
  echo "built in $((SECONDS - began)) s"

  echo "-- the RLN stubs (G532): all defined, none undefined"
  local stubs defined undefined
  stubs=$(sed -nE 's/^void (ffi_[a-z0-9_]+)\(void\).*/\1/p' "$stubsC" | sort -u)
  defined=$(nm_ "$bin" | awk '$2 ~ /^[Tt]$/ {sub(/^_/, "", $3); print $3}' | sort -u |
    comm -12 - <(echo "$stubs") | wc -l | tr -d ' ')
  undefined=$(nm_ -u "$bin" | sed 's/^_//' | grep -E '^ffi_' || true)
  echo "stubs: $(wc -l <<<"$stubs" | tr -d ' '), defined: $defined, undefined ffi_: ${undefined:-none}"
  if [ "$defined" != "$(wc -l <<<"$stubs" | tr -d ' ')" ] || [ -n "$undefined" ]; then
    echo "FAIL: the RLN stubs"
    ok=0
  fi

  echo "-- BoringSSL's allocator hooks on Mach-O (G939; none expected, Fable ruled on ELF)"
  local hooks
  hooks=$(nm_ -m "$bin" | grep OPENSSL_memory || true)
  echo "OPENSSL_memory_* symbols, any kind: ${hooks:-none}"
  [ -z "$hooks" ] || echo "NOTE: Mach-O carries the hooks; report it"

  # Counted before the strip, which drops local symbols.
  local boring
  boring=$(nm_ "$bin" | grep -c ' [tT] _SSL_do_handshake$' || true)
  "$toolchain/strip" -x "$bin"
  cat >"$fw/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>LogosDeliveryModule</string>
  <key>CFBundleIdentifier</key><string>co.logos.LogosDeliveryModule</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>LogosDeliveryModule</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$5</string></array>
  <key>CFBundleVersion</key><string>0.1.0</string>
  <key>MinimumOSVersion</key><string>$minIos</string>
</dict>
</plist>
EOF
  cp "$exportsList" "$dir/delivery_module_kit.exports"
  cp "$work/repo/logos_module/delivery_module.cddl" \
    "$work/repo/logos_module/delivery_module_configuration.cddl" "$dir/"

  echo "-- M1.6's audit of a library for a phone (G910)"
  # Nim's random bytes come from the Security framework (as core's frameworks).
  if ! mobile-audit --platform "$4" "${refuse[@]}" --exports "$exportsList" \
    --allow-needed /System/Library/Frameworks/Security.framework/Security "$bin"; then
    echo "FAIL: the audit of $bin"
    ok=0
  fi
  echo "-- the library"
  ls -l "$bin"
  otool -L "$bin" | sed 1d
  otool -l "$bin" | grep -A4 LC_BUILD_VERSION | grep -E 'platform|minos'
  echo "exports: $(nm_ -gU "$bin" | wc -l | tr -d ' ')"
  echo "BoringSSL of its own (a local SSL_do_handshake before the strip): $boring"
}

suite() { # suite TARGET SDKPATH DIR SUITE MODE FLAGS...
  local target=$1 sdkPath=$2 dir=$3 file=$4 mode=$5
  shift 5
  local name
  name=$(basename "$file" .nim)-$mode
  echo "-- building $name for $target"
  (cd "$work/repo" && nim c "$@" --os:ios --cpu:arm64 --cc:clang --hints:off \
    --nimcache:"$work/nc-tests/$target/$name" \
    --passC:"-target $target -isysroot $sdkPath" --passL:"-target $target -isysroot $sdkPath" \
    -o:"$dir/$name" "logos_module/tests/$file" </dev/null)
}

run() {
  echo "== Xcode"
  "$xcrun" xcodebuild -version | tr '\n' ' '
  echo
  framework iphoneos "$devSdk" "arm64-apple-ios$minIos" ios iPhoneOS
  framework iphonesimulator "$simSdk" "arm64-apple-ios$minIos-simulator" ios-simulator iPhoneSimulator
  if [ "$ok" != 1 ]; then
    echo "IOS_DELIVERY_FAILED (the frameworks)"
    return
  fi

  echo "== the contract suites"
  mkdir -p "$work/sim" "$work/device"
  while read -r file; do
    while read -r mode flags; do
      # shellcheck disable=SC2086
      suite "arm64-apple-ios$minIos-simulator" "$simSdk" "$work/sim" "$file" "$mode" $flags ||
        { echo "FAIL: building $file ($mode)"; ok=0; }
    done <<<"$modes"
    suite "arm64-apple-ios$minIos" "$devSdk" "$work/device" "$file" orc --mm:orc ||
      { echo "FAIL: building $file for a device"; ok=0; }
  done <<<"$suites"
  # The static check: each binary is arm64 for its platform (LC_BUILD_VERSION platform 7 is the
  # simulator, 2 a device).
  local b
  for b in "$work"/sim/* "$work"/device/*; do
    local want=7
    case "$b" in "$work"/device/*) want=2 ;; esac
    if ! otool -l "$b" | grep -A3 LC_BUILD_VERSION | grep -qE "platform $want$"; then
      echo "FAIL: $b is not for platform $want"
      ok=0
    fi
  done
  if [ "$ok" != 1 ]; then
    echo "IOS_DELIVERY_FAILED (the suites' builds)"
    return
  fi

  echo "== the simulator"
  local runtimes runtime device udid
  runtimes=$("$xcrun" simctl list runtimes -j)
  runtime=$(jq -r '[.runtimes[] | select(.isAvailable and (.identifier | test("SimRuntime\\.iOS-[0-9]+-[0-9]+$")))]
    | sort_by(.version | split(".") | map(tonumber)) | last | .identifier // empty' <<<"$runtimes")
  if [ -z "$runtime" ]; then
    echo "IOS_DELIVERY_FAILED: no iOS simulator runtime; run: xcodebuild -downloadPlatform iOS"
    return
  fi
  device=$(jq -r --arg r "$runtime" '.runtimes[] | select(.identifier == $r)
    | [.supportedDeviceTypes[] | select(.productFamily == "iPhone")] | first | .identifier // empty' <<<"$runtimes")
  udid=$("$xcrun" simctl create "lcn-m26-delivery-$$" "$device" "$runtime")
  echo "$udid" >"$work/udid"
  echo "booting $device on $runtime ($udid)"
  "$xcrun" simctl boot "$udid"
  if ! timeout 300 "$xcrun" simctl bootstatus "$udid" -b >/dev/null; then
    echo "the simulator did not report booted within 300 s; running the suites anyway"
  fi
  local fwSim=$out/iphonesimulator
  export SIMCTL_CHILD_DELIVERY_LIBRARY="$fwSim/LogosDeliveryModule.framework/LogosDeliveryModule"
  export SIMCTL_CHILD_DELIVERY_CONTRACT="$fwSim/delivery_module.cddl"
  export SIMCTL_CHILD_DELIVERY_METRICS_SOURCE_CONTRACT="$metricsCddl"
  export SIMCTL_CHILD_UNITTEST2_OUTPUT_LVL=VERBOSE
  local failed=0 name status began
  for b in "$work"/sim/*; do
    name=$(basename "$b")
    echo "=== $name"
    rm -rf "$work/tmp"
    mkdir "$work/tmp"
    export SIMCTL_CHILD_TMPDIR="$work/tmp/"
    export SIMCTL_CHILD_HOME="$work/tmp"
    began=$SECONDS
    status=0
    timeout 1200 "$xcrun" simctl spawn "$udid" "$b" </dev/null >"$work/$name.log" 2>&1 || status=$?
    cat "$work/$name.log"
    echo "--- $name: exit $status, $((SECONDS - began)) s, \
$(grep -c '\[OK[[:space:]]*\]' "$work/$name.log" || true) OK, \
$(grep -c '\[FAILED[[:space:]]*\]' "$work/$name.log" || true) FAILED, \
$(grep -c '\[SKIPPED[[:space:]]*\]' "$work/$name.log" || true) SKIPPED"
    [ "$status" = 0 ] || failed=1
  done
  "$xcrun" simctl shutdown "$udid" >/dev/null 2>&1 || true
  "$xcrun" simctl delete "$udid" >/dev/null 2>&1 || true
  : >"$work/udid"
  echo "the simulator $udid is deleted"
  if [ "$failed" = 0 ]; then
    echo "IOS_DELIVERY_OK"
  else
    echo "IOS_DELIVERY_FAILED (a suite)"
  fi
}

# `run` runs in the pipeline's subshell: its verdict is the transcript's last line.
run 2>&1 | tee "$out/transcript.txt"
grep -q '^IOS_DELIVERY_OK$' "$out/transcript.txt"
