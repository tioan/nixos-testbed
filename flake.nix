{
  description = "Reusable NixOS VM test bed: OIDC providers, reverse proxies, databases and a headless browser for end-to-end tests";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      testbed = import ./lib { inherit lib; };
      nixpkgsRev = nixpkgs.rev or "unknown";

      selftest = import ./tests/selftest {
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
        inherit testbed nixpkgsRev;
      };
    in
    {
      lib = testbed;

      # Every component as a NixOS module (each imports common.nix), and
      # all of them in `default`; enable with testbed.<name>.enable.
      nixosModules = testbed.components // {
        default = {
          imports = lib.attrValues testbed.components;
        };
      };

      packages = forSystems (pkgs: {
        testbed-ca = testbed.ca pkgs;
      });

      # The whole self-test matrix: nix build .#testbed.selftest.<combination>
      legacyPackages.x86_64-linux.testbed.selftest = selftest;

      checks =
        forSystems (pkgs: {
          testbed-ca = testbed.ca pkgs;
        })
        // {
          x86_64-linux = {
            testbed-ca = testbed.ca nixpkgs.legacyPackages.x86_64-linux;
            # The default combination; the rest stays out of `checks`.
            testbed-selftest = selftest.pocket-id-nginx-postgresql;
          };
        };

      formatter = forSystems (pkgs: pkgs.nixfmt-tree);
    };
}
