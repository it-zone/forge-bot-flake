{
  description = "Nix flake for forge-bot: package, NixOS and home-manager modules";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Source of forge-bot. When the source moves into this repository
    # (Cargo.toml at the root), it is used from here instead and this input
    # becomes unused.
    forge-bot = {
      url = "github:AgentaaU/forge-bot";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      forge-bot,
    }:
    let
      inherit (nixpkgs) lib;

      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      forAllSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # Prefer the source checked into this repository; fall back to the
      # forge-bot input.
      src = if builtins.pathExists ./Cargo.toml then ./. else forge-bot;
    in
    {
      packages = forAllSystems (pkgs: {
        forge-bot = pkgs.callPackage ./nix/package.nix { src = src; };
        forge-bot-tools = pkgs.callPackage ./nix/tools.nix { src = src; };
        default = self.packages.${pkgs.stdenv.hostPlatform.system}.forge-bot;
      });

      overlays.default = final: prev: {
        forge-bot = final.callPackage ./nix/package.nix { src = src; };
        forge-bot-tools = final.callPackage ./nix/tools.nix { src = src; };
      };

      nixosModules.default = import ./nix/module.nix;
      nixosModules.forge-bot = self.nixosModules.default;

      homeModules.default = import ./nix/hm-module.nix;
      homeModules.forge-bot = self.homeModules.default;

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            cargo
            rustc
            rustfmt
            clippy
          ];
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
