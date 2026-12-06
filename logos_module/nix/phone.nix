# delivery_module on phones (mobile plan M2.6; DECISIONS G939-G943).
#
# - Android (x86_64 Linux, where the NDK runs): `delivery-module-android-tests-<abi>`, the
#   contract suites (`tests/test_contract_*.nim`) built with the NDK under the desktop's three
#   host modes, each binary checked as common's suites are (G124: a PIE for the ABI that needs
#   only libraries every Android system has); and the app `test-android-delivery-module [DIR]`,
#   which boots an emulator as logos-sdk-common's test-android does (its SDK, API 35, x86_64,
#   its own adb server; needs /dev/kvm), runs the x86_64 suites against the x86_64 library as
#   plain programs under adb shell, writes DIR/transcript.txt and stops the emulator. arm64 is
#   built and checked, not run (G124 (a)).
# - iOS (aarch64-darwin): the app `ios-delivery-module [DIR]` needs Xcode, which Nix does not
#   pin (D31, I47). It builds `LogosDeliveryModule.framework` for arm64 devices and the arm64
#   simulator, audits both (G910), reports BoringSSL's hooks on Mach-O (G939), builds the
#   contract suites for the simulator (and once for a device, as a static check), runs them in
#   a simulator of its own from the newest iOS runtime installed, deletes it, and writes
#   DIR/transcript.txt.
{
  pkgs,
  lib,
  system,
  nim,
  deps,
  nimDerivation,
  libSrc,
  testSrc,
  extraPaths,
  logosSdkCommon,
  logosSdkNim,
  androidAbis,
  androidMinApi,
  androidNim,
  ndkBin,
  mobileAudit,
  mobileRefuse,
  phonePackages,
  contractFiles,
  contractModes,
}:
let
  metricsCddl = "${logosSdkCommon}/logos_sdk_common/contracts/lcn_metrics_source.cddl";

  androidTests =
    abi:
    let
      target = "${abi.triple}${androidMinApi}";
      machine = if abi.name == "x86_64" then "Advanced Micro Devices X86-64" else "AArch64";
    in
    nimDerivation {
      pname = "delivery-module-android-tests-${abi.name}";
      version = "0.1.0";
      src = testSrc;
      postConfigure = extraPaths;
      buildPhase = ''
        runHook preBuild
        export CC=${ndkBin}/clang CXX=${ndkBin}/clang++
        mkdir -p build/bin
      ''
      + lib.concatMapStrings (
        file:
        lib.concatStrings (
          lib.mapAttrsToList (mode: flags: ''
            ${androidNim}/bin/nim c ${flags} --os:android --cpu:${abi.cpu} --cc:clang --hints:off \
              --passC:--target=${target} --passL:--target=${target} \
              --passL:-Wl,-z,max-page-size=16384 \
              --nimcache:$TMPDIR/nimcache-${lib.removeSuffix ".nim" file}-${mode} \
              -o:build/bin/${lib.removeSuffix ".nim" file}-${mode} logos_module/tests/${file}
          '') contractModes
        )
      ) contractFiles
      + ''
        runHook postBuild
      '';
      # The static check (G124): each binary is a PIE for this ABI and needs only libraries
      # every Android system has.
      installPhase = ''
        runHook preInstall
        for b in build/bin/*; do
          header=$(${ndkBin}/llvm-readelf -h "$b")
          grep -q 'Machine: *${machine}' <<<"$header" || { echo "$b: not ${abi.name}"; exit 1; }
          grep -q 'Type: *DYN' <<<"$header" || { echo "$b: not a PIE"; exit 1; }
          extra=$(${ndkBin}/llvm-readelf -d "$b" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' \
            | grep -vxE 'lib(c|m|dl|log)\.so' || true)
          [ -z "$extra" ] || { echo "$b needs $extra"; exit 1; }
        done
        install -Dm755 -t $out/bin build/bin/*
        runHook postInstall
      '';
      dontFixup = true;
    };

  androidSdk = logosSdkCommon.packages.${system}.android-sdk;
  testAndroid = pkgs.writeShellApplication {
    name = "test-android-delivery-module";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
    ];
    text = ''
      sdk=${androidSdk}
      library=${phonePackages.delivery-module-android-x86_64}
      tests=${androidTests androidAbis.x86_64}
      # Built alongside, so a run also proves the arm64 library and suites build and pass their
      # checks: ${phonePackages.delivery-module-android-arm64} ${androidTests androidAbis.arm64}
      metricsCddl=${metricsCddl}
      systemImage="system-images;android-35;default;x86_64"
      ${builtins.readFile ./test-android.sh}
    '';
    meta.description = "Run delivery_module's contract suites on an Android emulator";
  };

  iosApp = pkgs.writeShellApplication {
    name = "ios-delivery-module";
    runtimeInputs = [
      nim
      mobileAudit
      pkgs.cmake
      pkgs.gnumake
      pkgs.coreutils
      pkgs.gnused
      pkgs.gnugrep
      pkgs.jq
    ];
    text = ''
      sources=${testSrc}
      sdkNim=${logosSdkNim}
      sdkCommon=${logosSdkCommon}
      metricsCddl=${metricsCddl}
      # The locked dependencies, one store path per line.
      deps=${lib.escapeShellArg (lib.concatMapStringsSep "\n" (d: "${d.src}") (lib.attrValues deps))}
      # The contract suites, one file name per line; the host modes, one "mode flags" per line.
      suites=${lib.escapeShellArg (lib.concatStringsSep "\n" contractFiles)}
      modes=${
        lib.escapeShellArg (
          lib.concatStringsSep "\n" (lib.mapAttrsToList (mode: flags: "${mode} ${flags}") contractModes)
        )
      }
      refuse=(${mobileRefuse})
      ${builtins.readFile ./ios.sh}
    '';
    meta.description = "Build delivery_module for iOS devices and the simulator, and run its contract suites in a simulator";
  };
in
{
  packages = lib.optionalAttrs (system == "x86_64-linux") (
    lib.mapAttrs' (
      name: abi: lib.nameValuePair "delivery-module-android-tests-${name}" (androidTests abi)
    ) androidAbis
  );
  apps =
    lib.optionalAttrs (system == "x86_64-linux") {
      test-android-delivery-module = {
        type = "app";
        program = lib.getExe testAndroid;
        inherit (testAndroid) meta;
      };
    }
    // lib.optionalAttrs (system == "aarch64-darwin") {
      ios-delivery-module = {
        type = "app";
        program = lib.getExe iosApp;
        inherit (iosApp) meta;
      };
    };
}
