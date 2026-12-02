# delivery_module's Nix outputs: the module library and its configuration declaration
# (the package), build checks (lcn-gen regen check, lint-callbacks, Q2 (c) stub/symbol/
# source checks, I160 C scan), and test suites (contract by-path + bridge impl + gcAssert).
#
# Built against lifted split `logos-sdk-common` (v0.1.0) and `logos-sdk-nim` (v0.2.0),
# using upstream `logos-delivery/nimble.lock` (stripped of the `nim` entry so Nix's Nim
# 2.2.14 overlay is used) paired with `nix/nimble-deps.json`.
#
# Q2 (c) (G532):
# - Built WITHOUT `-d:disable_rln` and WITHOUT zerokit `librln`.
# - `logos_delivery/waku/rln/rln_evm/rln_stubs.c` is compiled in-place via `{.compile.}`
#   in `src/module/rln_bridge.nim`.
# - No LTO (`-fno-lto` / default non-LTO).
# - Three build checks: symbols (all 41 stubs defined, 0 undefined ffi_/zerokit symbols),
#   sources (`tools/check_rln_sources.nim`), and counts (41 stubs == 41 importc names).
{
  system,
  logosSdkCommon,
  logosSdkNim,
  libSrc,
  testSrc,
}:
let
  t = logosSdkNim.lib.forSystem system;
  inherit (t) pkgs nim;
  lib = pkgs.lib;
  hostPlatform = pkgs.stdenv.hostPlatform;
  lcnGen = lib.getExe logosSdkNim.packages.${system}.lcn-gen;

  # Read upstream logos-delivery/nimble.lock without modifying it; drop the `nim` entry
  # (G436: Nix provides Nim 2.2.14 via logos-sdk-common's overlay).
  rawLock = builtins.fromJSON (builtins.readFile ../../nimble.lock);
  lockWithoutNim = rawLock // {
    packages = builtins.removeAttrs rawLock.packages [ "nim" ];
  };

  deps = logosSdkCommon.lib.mkDeps {
    inherit pkgs;
    lock = lockWithoutNim;
    hashesFile = ./nimble-deps.json;
  };
  nimDerivation = t.mkNimDerivation { inherit nim deps; };

  ext = if hostPlatform.isDarwin then "dylib" else "so";
  exportsFlag =
    if hostPlatform.isDarwin then
      "--passL:-Wl,-exported_symbols_list,logos_module/generated/delivery_module_kit.exports"
    else
      "--passL:-Wl,--version-script=logos_module/generated/delivery_module_kit.map";

  # BoringSSL (under lsquic) and Leopard-RS are C++; on Linux link libstdc++ explicitly.
  # No LTO (Q2 (c), addendum §10.4).
  cxxFlags = lib.optionalString hostPlatform.isLinux "--passL:-lstdc++";
  libraryLinkFlags =
    cxxFlags + lib.optionalString hostPlatform.isLinux " --passL:-Wl,-z,defs";

  # nat_traversal's bundled C libraries (miniupnpc, libnatpmp), built in writable copy
  # laid out by nimDerivation (mirroring logos-delivery/nix/default.nix).
  natBuild = ''
    nat="nimbledeps/pkgs2/${deps.nat_traversal.dirName}"
    make -C "$nat/vendor/miniupnp/miniupnpc" CFLAGS="-Os -fPIC" build/libminiupnpc.a
    make -C "$nat/vendor/libnatpmp-upstream" \
      CFLAGS="-Wall -Os -fPIC -DENABLE_STRNATPMPERR -DNATPMP_MAX_RETRIES=4" libnatpmp.a
  '';

  extraPaths = ''
    echo "--path:\"$PWD\"" >> nimble.paths
    echo '--path:"${logosSdkNim}"' >> nimble.paths
    echo '--path:"${logosSdkCommon}"' >> nimble.paths
  '';

  commonNativeBuildInputs = [
    pkgs.gnumake
    pkgs.which
    pkgs.cmake
    pkgs.git
  ]
  ++ lib.optionals hostPlatform.isDarwin [ pkgs.darwin.cctools ];

  # Q2 (c) build checks #1 (symbols) and #3 (counts) on the built module library.
  stubChecks = file: ''
    rln=logos_delivery/waku/rln/rln_evm
    sed -nE 's/^void (ffi_[a-z0-9_]+)\(void\).*/\1/p' "$rln/rln_stubs.c" | sort -u > stubs.txt
    grep -oE 'importc: *"ffi_[a-z0-9_]+"' "$rln/librln_interface.nim" \
      | sed -E 's/.*"(ffi_[a-z0-9_]+)"/\1/' | sort -u > importc.txt
    nm ${file} | sed -E 's/^[0-9a-fA-F]* *//; s/ _?/ /' | awk '{print $1, $2}' > nm.txt
    {
      stubCount=$(wc -l < stubs.txt)
      importcCount=$(wc -l < importc.txt)
      echo "Q2(c) counts: stubs=$stubCount importc=$importcCount"
      if [ "$stubCount" -ne 41 ]; then
        echo "FAIL: expected 41 stubs, got $stubCount"
      fi
      if ! cmp -s stubs.txt importc.txt; then
        echo "FAIL: stubs and importc names differ"
        diff -u stubs.txt importc.txt || true
      fi
      defined=$(awk '$1 ~ /^[Tt]$/ {print $2}' nm.txt | sort -u | comm -12 - stubs.txt | wc -l)
      undefined=$(awk '$1 == "U" {print $2}' nm.txt | grep -E '^ffi_' | sort -u || true)
      echo "Q2(c) symbols: defined stubs=$defined"
      [ "$defined" -eq "$stubCount" ] || echo "FAIL: not every stub is defined in ${file}"
      [ -z "$undefined" ] || { echo "FAIL: undefined ffi_ symbols:"; echo "$undefined"; }
      zk=$(awk '$1 == "U" {print $2}' nm.txt | grep -iE 'rln|zerokit|ark_|semaphore' || true)
      [ -z "$zk" ] || { echo "FAIL: undefined zerokit-like symbols:"; echo "$zk"; }
    } > stub-checks.txt
    cat stub-checks.txt
    ! grep -q '^FAIL' stub-checks.txt
  '';

  package = nimDerivation {
    pname = "delivery-module";
    version = "0.1.0";
    src = libSrc;
    nativeBuildInputs = commonNativeBuildInputs;
    buildInputs = lib.optionals hostPlatform.isLinux [ pkgs.stdenv.cc.cc.lib ];
    dontUseCmakeConfigure = true;
    postConfigure = natBuild + extraPaths;
    buildPhase = ''
      runHook preBuild
      (
        cd logos_module
        ${lcnGen} kit --confined --async-api \
          --interface:${logosSdkCommon}/logos_sdk_common/contracts/lcn_metrics_source.cddl \
          --configuration:delivery_module_configuration.cddl \
          --configuration-root:delivery.configuration \
          --out:$TMPDIR/generated \
          delivery_module.cddl
        ${lcnGen} calls --out:$TMPDIR/generated contracts/rln_module.cddl
        ${lcnGen} calls --out:$TMPDIR/generated contracts/libp2p_module.cddl
        if ! diff -r $TMPDIR/generated generated; then
          echo "logos_module/generated/ is not what lcn-gen writes: regenerate it" >&2
          exit 1
        fi
        ${lcnGen} lint-callbacks --self-test
        ${lcnGen} lint-callbacks src generated tools
      )
      # Q2 (c) check #2: sources check across logos_delivery/.
      nim c -r --hints:off --mm:refc -d:release \
        --nimcache:$TMPDIR/nimcache-rln-sources -o:$TMPDIR/check_rln_sources \
        logos_module/tools/check_rln_sources.nim logos_delivery

      mkdir -p build
      nim c --parallelBuild:''${NIX_BUILD_CORES:-4} --hints:off --mm:refc -d:release \
        -d:noSignalHandler -d:git_version=afdfc7e5 \
        --import:logos_sdk_common/base/hostsignals \
        ${exportsFlag} ${libraryLinkFlags} --app:lib --nimMainPrefix:liblogos_delivery_module \
        --nimcache:$TMPDIR/nimcache-library -o:build/liblogos_delivery_module.${ext} \
        logos_module/src/delivery_module.nim

      # Q2 (c) checks #1 (symbols) and #3 (counts) on the built library.
      ${stubChecks "build/liblogos_delivery_module.${ext}"}

      # I160: C scan for Nim draft 226 (positive control first, then library C).
      nim c --hints:off --mm:refc -d:release --nimcache:$TMPDIR/nimcache-constscan \
        -o:$TMPDIR/constscan logos_module/tools/constscan.nim
      nim c --compileOnly --hints:off --mm:refc -d:release -d:noSignalHandler \
        --nimcache:$TMPDIR/nimcache-226 logos_module/tools/constscan226/constseq5.nim
      $TMPDIR/constscan control $TMPDIR/nimcache-226
      if ! $TMPDIR/constscan check $TMPDIR/nimcache-library logos_module/tools/constscan.list; then
        echo "=== constscan print (for review) ==="
        $TMPDIR/constscan print $TMPDIR/nimcache-library
        exit 1
      fi

      # Configuration declaration CBOR, checked against kit roots.
      nim c -r --hints:off --mm:refc -d:release \
        --nimcache:$TMPDIR/nimcache-declaration -o:$TMPDIR/declaration \
        logos_module/tools/declaration.nim \
        logos_module/delivery_module_configuration.cddl build/configuration-declaration.cbor
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 build/liblogos_delivery_module.${ext} $out/lib/liblogos_delivery_module.${ext}
    ''
    + lib.optionalString hostPlatform.isDarwin ''
      install_name_tool -id $out/lib/liblogos_delivery_module.dylib \
        $out/lib/liblogos_delivery_module.dylib
    ''
    + ''
      install -Dm644 build/configuration-declaration.cbor $out/configuration-declaration.cbor
      install -Dm644 logos_module/delivery_module.cddl $out/delivery_module.cddl
      install -Dm644 logos_module/delivery_module_configuration.cddl \
        $out/delivery_module_configuration.cddl
      install -Dm644 stub-checks.txt $out/stub-checks.txt
      # [DECISIONS G438] Deployment library must hold neither test-hook nor strict marker.
      if grep -rlaF LCN_TEST_HOOKS_BUILD $out; then
        echo "the library holds LCN_TEST_HOOKS_BUILD" >&2
        exit 1
      fi
      if grep -rlaF LCN_KIT_STRICT_DESTROY_BUILD $out; then
        echo "the deployment library holds LCN_KIT_STRICT_DESTROY_BUILD" >&2
        exit 1
      fi
      runHook postInstall
    '';
    meta.description = "delivery_module: logos-delivery (Waku + Messaging) as a Logos Core module";
  };

  # Test suites (plan §8):
  # - `test_contract_*`: drives the built library by path (`DELIVERY_LIBRARY`), host side
  #   built under orc, refc, orc-release (condition 2).
  #   `test_contract_freeze` reads only the documents (contracts/v1.cddl, v1.freeze).
  # - `test_impl_*`: links module internals (refc, as logos-delivery uses refc), including
  #   a `-d:useGcAssert` pass (I160).
  testFiles = lib.filter (f: lib.hasPrefix "test_" f && lib.hasSuffix ".nim" f) (
    builtins.attrNames (builtins.readDir ../tests)
  );
  contractFiles = lib.filter (lib.hasPrefix "test_contract_") testFiles;
  implFiles = lib.filter (lib.hasPrefix "test_impl_") testFiles;

  contractModes = {
    orc = "--mm:orc";
    refc = "--mm:refc";
    orc-release = "--mm:orc -d:release";
  };

  mkContractSuite =
    {
      name,
      file,
      flags,
    }:
    nimDerivation {
      inherit name;
      src = testSrc;
      postConfigure = extraPaths;
      buildPhase = ''
        runHook preBuild
        export HOME=$TMPDIR
        export DELIVERY_LIBRARY=${package}/lib/liblogos_delivery_module.${ext}
        export DELIVERY_CONTRACT=${package}/delivery_module.cddl
        export DELIVERY_METRICS_SOURCE_CONTRACT=${logosSdkCommon}/logos_sdk_common/contracts/lcn_metrics_source.cddl
        nim c -r --hints:off ${flags} --nimcache:$TMPDIR/nimcache \
          --outdir:$TMPDIR/out logos_module/tests/${file}
        runHook postBuild
      '';
    };

  mkImplSuite =
    {
      name,
      file,
      extraFlags ? "",
    }:
    nimDerivation {
      inherit name;
      src = testSrc;
      nativeBuildInputs = commonNativeBuildInputs;
      buildInputs = lib.optionals hostPlatform.isLinux [ pkgs.stdenv.cc.cc.lib ];
      dontUseCmakeConfigure = true;
      postConfigure = natBuild + extraPaths;
      buildPhase = ''
        runHook preBuild
        export HOME=$TMPDIR
        nim c -r --parallelBuild:''${NIX_BUILD_CORES:-4} --hints:off \
          --mm:refc -d:release -d:git_version=afdfc7e5 ${extraFlags} ${cxxFlags} \
          --nimcache:$TMPDIR/nimcache --outdir:$TMPDIR/out \
          logos_module/tests/${file}
        runHook postBuild
      '';
    };

  contractChecks = lib.listToAttrs (
    lib.concatMap (
      file:
      lib.mapAttrsToList (
        mode: flags:
        let
          name = "delivery-module-${lib.removeSuffix ".nim" file}-${mode}";
        in
        lib.nameValuePair name (mkContractSuite { inherit name file flags; })
      ) contractModes
    ) contractFiles
  );

  implChecks = lib.listToAttrs (
    map (
      file:
      let
        name = "delivery-module-${lib.removeSuffix ".nim" file}-refc";
      in
      lib.nameValuePair name (mkImplSuite { inherit name file; })
    ) implFiles
  );

  # I160: one run of an implementation suite with `-d:useGcAssert` to catch any draft-226
  # refc assertion on executed paths.
  gcAssertChecks = lib.listToAttrs (
    map (
      file:
      let
        name = "delivery-module-${lib.removeSuffix ".nim" file}-gcassert";
      in
      lib.nameValuePair name (mkImplSuite {
        inherit name file;
        extraFlags = "-d:useGcAssert";
      })
    ) (lib.take 1 implFiles)
  );

  checks = contractChecks // implChecks // gcAssertChecks;

  devPaths = pkgs.runCommand "delivery-module-nimble-paths" { } (
    ''
      echo '--noNimblePath' > $out
      echo '--path:"${logosSdkNim}"' >> $out
      echo '--path:"${logosSdkCommon}"' >> $out
    ''
    + lib.concatMapStrings (dep: ''
      srcDir=$(sed -nE 's/^[[:space:]]*srcDir[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' \
        ${dep.src}/*.nimble | head -1)
      echo "--path:\"${dep.src}''${srcDir:+/$srcDir}\"" >> $out
    '') (lib.attrValues deps)
  );
in
{
  inherit package checks devPaths;
}
