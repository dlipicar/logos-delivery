# delivery_module's flake: the Logos Delivery module library and its configuration
# declaration as a Nix package (nix/delivery-module.nix), built against the lifted split
# `logos-sdk-nim` (v0.2.12) and `logos-sdk-common` (v0.1.11), with build checks and test
# suites as checks.
#
# Lives in `logos_module/` so upstream `logos-delivery` files (including root `flake.nix`
# and `nimble.lock`) stay completely untouched (plan §3.1, G530).
{
  description = "delivery_module: logos-delivery (Waku + Messaging) as a Logos Core module";

  inputs = {
    logos-sdk-common = {
      url = "github:logos-co/logos-sdk-common/e701e580de3b497ed4d1d22a11bc7292c000124c";
    };
    logos-sdk-nim = {
      url = "github:logos-co/logos-sdk-nim/ca32af69b9e5ca02d594635117820c82f8b9da66";
      inputs.nixpkgs.follows = "logos-sdk-common/nixpkgs";
    };
    nixpkgs.follows = "logos-sdk-common/nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      logos-sdk-common,
      logos-sdk-nim,
    }:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      # Upstream logos-delivery files needed to build delivery_module, plus logos_module/
      # (leaving tests/ out of libSrc so test edits don't rebuild the library).
      libFiles = [
        ../logos_delivery
        ../logos_delivery.nim
        ../logos_delivery.nimble
        ../config.nims
        ../nimble.lock
        ../tools/confutils
        ../rest
        ../metrics
        ./config.nims
        ./delivery_module.cddl
        ./delivery_module_configuration.cddl
        ./contracts
        ./generated
        ./src
        ./tools
        ./link
      ];
      libSrc = lib.fileset.toSource {
        root = ../.;
        fileset = lib.fileset.unions libFiles;
      };
      testSrc = lib.fileset.toSource {
        root = ../.;
        fileset = lib.fileset.unions (libFiles ++ [ ./tests ]);
      };
      outputsFor =
        system:
        import ./nix/delivery-module.nix {
          inherit system libSrc testSrc;
          logosSdkCommon = logos-sdk-common;
          logosSdkNim = logos-sdk-nim;
        };
    in
    {
      packages = lib.genAttrs systems (
        system:
        let
          o = outputsFor system;
        in
        {
          delivery-module = o.package;
          default = o.package;
          dev-paths = o.devPaths;
        }
        // o.phonePackages
      );
      checks = lib.genAttrs systems (system: (outputsFor system).checks);
      # The phone apps (G939-G943): the Android emulator run, and the iOS build and run.
      apps = lib.genAttrs systems (system: (outputsFor system).phoneApps);
    };
}
