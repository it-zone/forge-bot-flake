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
    # Agent CLIs for the pi-rpc adapter; `pi` is re-exported below.
    llm-agents.url = "github:numtide/llm-agents.nix";
  };

  outputs =
    {
      self,
      nixpkgs,
      forge-bot,
      llm-agents,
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
        # The pi coding agent, taken from llm-agents.nix.
        pi = llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.pi;
        default = self.packages.${pkgs.stdenv.hostPlatform.system}.forge-bot;
      });

      overlays.default = final: _prev: {
        forge-bot = final.callPackage ./nix/package.nix { src = src; };
        forge-bot-tools = final.callPackage ./nix/tools.nix { src = src; };
        pi = llm-agents.packages.${final.stdenv.hostPlatform.system}.pi;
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
