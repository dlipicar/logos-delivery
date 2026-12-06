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

  # Android (G939-G943): the NDK of logos-sdk-common (I46, G915), API 33 (I46), the two ABIs of
  # G124, and M1.6's audit with G900's list of what a phone library must not call.
  androidMinApi = "33";
  androidNdk = logosSdkCommon.packages.${system}.android-ndk;
  ndkLlvm = "${androidNdk}/libexec/android-sdk/ndk-bundle/toolchains/llvm/prebuilt/linux-x86_64";
  ndkBin = "${ndkLlvm}/bin";
  mobileAudit = logosSdkCommon.packages.${system}.mobile-audit;
  androidAbis = {
    x86_64 = {
      name = "x86_64";
      cpu = "amd64";
      triple = "x86_64-linux-android";
      audit = "android-x86_64";
      leopardCxx = "-mssse3";
    };
    arm64 = {
      name = "arm64";
      cpu = "arm64";
      triple = "aarch64-linux-android";
      audit = "android-arm64";
      leopardCxx = "-DANDROID";
    };
  };
  # [G941] nixpkgs' nim-wrapper writes `os = "Linux"` and `cpu = "amd64"` into its global
  # nim.cfg and config.nims, which execute after passCmd1 parses `--os:android --cpu:...` and
  # before delivery's `config.nims`. On arm64 that makes `config.nims` see `defined(amd64)`
  # and pass `-mssse3` to NDK clang. Wrap `nim-unwrapped-2_2` with its upstream config plus
  # `$CC`/`$CXX` and `NIX_BUILD_CORES` (G769), without host os/cpu overrides (as M2.5 G936).
  androidNimCfg = pkgs.runCommand "nim-android-config" { } ''
    mkdir -p $out
    cp ${pkgs.buildPackages.nim-unwrapped-2_2}/nim/config/* $out/
    chmod -R u+w $out
    cat >> $out/nim.cfg <<'EOF'

    clang.cpp.exe %= "$CXX"
    clang.cpp.linkerexe %= "$CXX"
    clang.exe %= "$CC"
    clang.linkerexe %= "$CC"
    EOF
    cat >> $out/config.nims <<'EOF'

    if existsEnv"NIX_BUILD_CORES" and not existsEnv"IN_NIX_SHELL":
      switch("parallelBuild", getEnv"NIX_BUILD_CORES")
    EOF
  '';
  androidNim = pkgs.writeShellScriptBin "nim" ''
    export NIM_CONFIG_PATH=${androidNimCfg}
    exec ${pkgs.buildPackages.nim-unwrapped-2_2}/bin/nim "$@"
  '';

  mobileRefuse = lib.escapeShellArgs (
    map (s: "--refuse=${s}") [
      "dlopen"
      "android_dlopen_ext"
      "dlsym"
      "dlvsym"
      "posix_spawn*"
      "fork"
      "vfork"
      "exec*"
      "fexecve"
      "system"
      "popen"
    ]
  );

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
  stubChecks = nm: file: ''
    rln=logos_delivery/waku/rln/rln_evm
    sed -nE 's/^void (ffi_[a-z0-9_]+)\(void\).*/\1/p' "$rln/rln_stubs.c" | sort -u > stubs.txt
    grep -oE 'importc: *"ffi_[a-z0-9_]+"' "$rln/librln_interface.nim" \
      | sed -E 's/.*"(ffi_[a-z0-9_]+)"/\1/' | sort -u > importc.txt
    ${nm} ${file} | sed -E 's/^[0-9a-fA-F]* *//; s/ _?/ /' | awk '{print $1, $2}' > nm.txt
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

  # [DECISIONS G939] BoringSSL's three allocator hooks, closed on every ELF target: `link/hidden.c`
  # declares them weak and hidden in the library's own link, beside its version script. The
  # library's own check then refuses any `OPENSSL_memory_*` entry in its dynamic table, no name
  # allowed, and a planted control relinks the same objects without hidden.o (Nim's own link
  # command, from the build's JSON) to show the check refusing that library. Mach-O has no
  # such symbols (`crypto/mem.cc` declares them weak under `__ELF__` alone): nothing is linked
  # there, and the check runs to show it.
  hookCheck = readelf: ''
    hook_check() { # hook_check LIBRARY
      local syms
      syms=$(${readelf} "$1")
      if grep -E 'OPENSSL_memory_' <<<"$syms"; then
        echo "FAIL: $1 has OPENSSL_memory_* in its dynamic table (G939)"
        return 1
      fi
      echo "hooks: no OPENSSL_memory_* in the dynamic table of $1"
    }
  '';
  plantedHooks = library: ''
    # The planted control (G939): Nim's own link command, less hidden.o, must give a library
    # the check refuses. Nim names the build JSON after the output library's stem.
    linkcmd=$(jq -r .linkcmd $TMPDIR/nimcache-library/liblogos_delivery_module.json)
    hidden=$TMPDIR/hidden.o
    built=$PWD/${library}
    case "$linkcmd" in
      *"$hidden"*) ;;
      *) echo "FAIL: Nim's link command has no $hidden" >&2; exit 1 ;;
    esac
    case "$linkcmd" in
      *"$built"*) ;;
      *) echo "FAIL: Nim's link command does not write $built" >&2; exit 1 ;;
    esac
    planted=''${linkcmd//"$hidden"/}
    plantedOut=$TMPDIR/planted-$(basename ${library})
    planted=''${planted//"$built"/$plantedOut}
    sh -c "$planted"
    if hook_check "$plantedOut" > planted-hooks.txt; then
      cat planted-hooks.txt
      echo "FAIL: the hook check passed a library linked without hidden.o" >&2
      exit 1
    fi
    for hook in OPENSSL_memory_alloc OPENSSL_memory_free OPENSSL_memory_get_size; do
      grep -q "$hook" planted-hooks.txt
    done
    echo "planted control: without hidden.o the check refuses the library:"
    cat planted-hooks.txt
  '';

  # The library for the desktop (`abi = null`) or for one Android ABI (G939-G943).
  mkLibrary =
    abi:
    let
      android = abi != null;
      elf = android || hostPlatform.isLinux;
      libExt = if android then "so" else ext;
      library = "build/liblogos_delivery_module.${libExt}";
      nmTool = if android then "${ndkBin}/llvm-nm" else "nm";
      readelf =
        if android then
          "${ndkBin}/llvm-readelf --dyn-syms -W"
        else if hostPlatform.isLinux then
          "readelf --dyn-syms -W"
        else
          "nm -m";
      target = lib.optionalString android "${abi.triple}${androidMinApi}";
      # Host tools (the checks' own programs) build with the host's compilers, not the NDK's.
      hostTools = lib.optionalString android "unset CC CXX; export PATH=\${PATH#${ndkBin}:}";
      # Leopard-RS is built by nim-leopard's own cmake call, which no Nim flag reaches: its
      # compilers, flags and archiver come from here, as upstream's Android targets give them
      # (the Makefile's ANDROID_NIM_PARAMS): no OpenMP, no -march=native. On arm64, ANDROID
      # defined as upstream does (`__aarch64__` takes Leopard-RS' sse2neon path either way). On
      # x86_64 not: with ANDROID defined, Leopard-RS' LEO_TARGET_MOBILE path has neither NEON
      # nor sse2neon there and still calls SSE intrinsics (LeopardCommon.cpp l.194), so
      # upstream's amd64 target does not build. x86_64 takes the desktop's portable x86 path
      # instead, with config.nims' baseline flag (`-mssse3`, which the Android x86_64 ABI
      # guarantees). G941.
      leopardFlags = lib.concatStringsSep " " [
        "-DCMAKE_BUILD_TYPE=Release"
        "-DENABLE_OPENMP=off"
        "-DCMAKE_POSITION_INDEPENDENT_CODE=ON"
        "-DCOMPILER_SUPPORTS_MARCH_NATIVE=FALSE"
        "-DCMAKE_SYSTEM_NAME=Linux"
        "-DCMAKE_C_COMPILER=${ndkBin}/clang"
        "-DCMAKE_CXX_COMPILER=${ndkBin}/clang++"
        "-DCMAKE_C_FLAGS=--target=${target}"
        "'-DCMAKE_CXX_FLAGS=--target=${target} ${abi.leopardCxx}'"
        "-DCMAKE_AR=${ndkBin}/llvm-ar"
        "-DCMAKE_RANLIB=${ndkBin}/llvm-ranlib"
      ];
      platformFlags =
        if android then
          lib.concatStringsSep " " [
            "--os:android"
            "--cpu:${abi.cpu}"
            "--cc:clang"
            "--passC:--target=${target}"
            "--passL:--target=${target}"
            "--passL:-Wl,--version-script=logos_module/generated/delivery_module_kit.map"
            "--passL:$TMPDIR/hidden.o"
            "--passL:-Wl,-soname,liblogos_delivery_module.so"
            "--passL:-Wl,-z,max-page-size=16384"
            "--passL:-Wl,-z,defs"
            # BoringSSL and Leopard-RS are C++: the NDK's static libc++ (I46), never
            # libc++_shared.so. Nim links with the C driver, so it is named here.
            "--passL:-lc++_static"
            "--passL:-lc++abi"
            "-d:LeopardExtraCompilerFlags=-fno-openmp"
            "-d:LeopardExtraLinkerFlags=-fno-openmp"
            # sqlite3_abi compiles SQLite's amalgamation with no flags of its own, so SQLite's
            # loadable extensions bring dlopen and dlsym, which G900 refuses on a phone.
            # Nothing in delivery loads an extension (G941).
            "--passC:-DSQLITE_OMIT_LOAD_EXTENSION"
          ]
        else
          "${exportsFlag} ${libraryLinkFlags}"
          + lib.optionalString hostPlatform.isLinux " --passL:$TMPDIR/hidden.o";
    in
    nimDerivation {
      pname = if android then "delivery-module-android-${abi.name}" else "delivery-module";
      version = "0.1.0";
      src = libSrc;
      nativeBuildInputs = commonNativeBuildInputs ++ lib.optionals elf [ pkgs.jq ];
      buildInputs = lib.optionals (hostPlatform.isLinux && !android) [ pkgs.stdenv.cc.cc.lib ];
      dontUseCmakeConfigure = true;
      # Nothing of delivery imports nat_traversal (`logos_delivery.nimble`: it is in the graph
      # only through eth), so its archives are built on the desktop as before and not for a
      # phone. NAT goes through libp2p's libplum, which Nim compiles like any other C.
      postConfigure = lib.optionalString (!android) natBuild + extraPaths;
      buildPhase = ''
        runHook preBuild
      ''
      + lib.optionalString android ''
        export CC=${ndkBin}/clang CXX=${ndkBin}/clang++
        export PATH=${ndkBin}:$PATH
      ''
      + ''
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
        (
          ${hostTools}
          nim c -r --hints:off --mm:refc -d:release \
            --nimcache:$TMPDIR/nimcache-rln-sources -o:$TMPDIR/check_rln_sources \
            logos_module/tools/check_rln_sources.nim logos_delivery
        )

        mkdir -p build
      ''
      + lib.optionalString elf ''
        $CC ${lib.optionalString android "--target=${target}"} -O2 -fPIC -c \
          -o $TMPDIR/hidden.o logos_module/link/hidden.c
      ''
      + ''
        ${if android then "${androidNim}/bin/nim" else "nim"} c --parallelBuild:''${NIX_BUILD_CORES:-4} --hints:off --mm:refc -d:release \
          -d:noSignalHandler -d:git_version=afdfc7e5 \
          --import:logos_sdk_common/base/hostsignals \
          ${platformFlags} \
          ${lib.optionalString android ''"-d:LeopardCmakeFlags=${leopardFlags}"''} \
          --app:lib --nimMainPrefix:liblogos_delivery_module \
          --nimcache:$TMPDIR/nimcache-library -o:${library} \
          logos_module/src/delivery_module.nim

        # Q2 (c) checks #1 (symbols) and #3 (counts) on the built library.
        ${stubChecks nmTool library}

        # G939: no OPENSSL_memory_* in the dynamic table (on Mach-O, the report of none).
        ${hookCheck readelf}
        hook_check ${library} | tee hooks.txt
      ''
      + lib.optionalString elf (plantedHooks library)
      + lib.optionalString android ''
        set -o pipefail
        # Counted before the strip, which drops local symbols.
        boring=$(${ndkBin}/llvm-nm ${library} | grep -c ' [tT] SSL_do_handshake$' || true)
        ${ndkBin}/llvm-strip --strip-unneeded ${library}
        # G910: M1.6's audit of a library for a phone.
        ${lib.getExe mobileAudit} --platform ${abi.audit} --platform-libs ${ndkLlvm}/sysroot/usr/lib/${abi.triple}/${androidMinApi} \
          ${mobileRefuse} --exports logos_module/generated/delivery_module_kit.map \
          ${library} | tee audit.txt
        {
          echo "== ${library} (${abi.name})"
          ls -l ${library}
          ${ndkBin}/llvm-readelf -h ${library} | grep -E 'Machine|Type'
          ${ndkBin}/llvm-readelf -d ${library} | grep -E 'NEEDED|SONAME'
          echo "exports: $(${ndkBin}/llvm-nm -D --defined-only ${library} | wc -l)"
          echo "BoringSSL of its own (a local SSL_do_handshake before the strip): $boring"
        } | tee library.txt
      ''
      + ''
        # I160: C scan for Nim draft 226 (positive control first, then library C).
        (
          ${hostTools}
          nim c --hints:off --mm:refc -d:release --nimcache:$TMPDIR/nimcache-constscan \
            -o:$TMPDIR/constscan logos_module/tools/constscan.nim
          nim c --compileOnly --hints:off --mm:refc -d:release -d:noSignalHandler \
            --nimcache:$TMPDIR/nimcache-226 logos_module/tools/constscan226/constseq5.nim
        )
        $TMPDIR/constscan control $TMPDIR/nimcache-226
        if ! $TMPDIR/constscan check $TMPDIR/nimcache-library logos_module/tools/constscan.list; then
          echo "=== constscan print (for review) ==="
          $TMPDIR/constscan print $TMPDIR/nimcache-library
          exit 1
        fi

        # Configuration declaration CBOR, checked against kit roots.
        (
          ${hostTools}
          nim c -r --hints:off --mm:refc -d:release \
            --nimcache:$TMPDIR/nimcache-declaration -o:$TMPDIR/declaration \
            logos_module/tools/declaration.nim \
            logos_module/delivery_module_configuration.cddl build/configuration-declaration.cbor
        )
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        install -Dm755 ${library} $out/lib/liblogos_delivery_module.${libExt}
      ''
      + lib.optionalString (hostPlatform.isDarwin && !android) ''
        install_name_tool -id $out/lib/liblogos_delivery_module.dylib \
          $out/lib/liblogos_delivery_module.dylib
      ''
      + ''
        install -Dm644 build/configuration-declaration.cbor $out/configuration-declaration.cbor
        install -Dm644 logos_module/delivery_module.cddl $out/delivery_module.cddl
        install -Dm644 logos_module/delivery_module_configuration.cddl \
          $out/delivery_module_configuration.cddl
        install -Dm644 stub-checks.txt $out/stub-checks.txt
        install -Dm644 hooks.txt $out/hooks.txt
      ''
      + lib.optionalString elf ''
        install -Dm644 planted-hooks.txt $out/planted-hooks.txt
      ''
      + lib.optionalString android ''
        install -Dm644 audit.txt $out/audit.txt
        install -Dm644 library.txt $out/library.txt
        install -Dm644 logos_module/generated/delivery_module_kit.map $out/delivery_module_kit.map
      ''
      + ''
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
      # The host's strip and patchelf have no business with an Android library.
      dontFixup = android;
      meta.description =
        "delivery_module: logos-delivery (Waku + Messaging) as a Logos Core module"
        + lib.optionalString android " (Android ${abi.name})";
    };

  package = mkLibrary null;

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
  # The phone outputs (G939-G943): Android on x86_64 Linux, where the NDK runs; iOS on the Mac,
  # by an app, with Xcode (nix/phone.nix).
  phoneLibraries = lib.optionalAttrs (system == "x86_64-linux") (
    lib.mapAttrs' (
      name: abi: lib.nameValuePair "delivery-module-android-${name}" (mkLibrary abi)
    ) androidAbis
  );
  phone = import ./phone.nix {
    inherit
      pkgs
      lib
      system
      nim
      deps
      nimDerivation
      libSrc
      testSrc
      extraPaths
      logosSdkCommon
      logosSdkNim
      androidAbis
      androidMinApi
      androidNim
      ndkBin
      mobileAudit
      mobileRefuse
      contractModes
      ;
    # Only the by-path contract suite runs on phones (`test_contract_freeze` reads the host
    # git tree via `currentSourcePath()` and runs in desktop `nix flake check`).
    contractFiles = [ "test_contract_delivery.nim" ];
    phonePackages = phoneLibraries;
  };
  phonePackages = phoneLibraries // phone.packages;
  phoneApps = phone.apps;
in
{
  inherit
    package
    checks
    devPaths
    phonePackages
    phoneApps
    ;
}
