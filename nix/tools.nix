{
  lib,
  writeShellApplication,
  symlinkJoin,
  coreutils,
  curl,
  gawk,
  git,
  gnugrep,
  gnused,
  jq,
  openssl,
  forgejo-cli,
  src,
}:

let
  version = (lib.importTOML "${src}/Cargo.toml").package.version;

  wrapper =
    {
      name,
      script,
      runtimeInputs,
    }:
    writeShellApplication {
      name = "forge-bot-${name}";
      inherit runtimeInputs;
      # The upstream script runs from its own directory, so helper calls such
      # as `detect-repo.sh` keep resolving inside the source tree.
      text = ''
        exec ${src}/contrib/${script} "$@"
      '';
    };
in
symlinkJoin {
  name = "forge-bot-tools-${version}";

  paths = [
    (wrapper {
      name = "detect-repo";
      script = "detect-repo.sh";
      runtimeInputs = [
        git
        gnused
        coreutils
      ];
    })
    (wrapper {
      name = "register-webhook";
      script = "register-webhook.sh";
      runtimeInputs = [
        curl
        git
        gnugrep
        gnused
        jq
        forgejo-cli
        coreutils
      ];
    })
    (wrapper {
      name = "test-webhook";
      script = "test-webhook.sh";
      runtimeInputs = [
        curl
        gawk
        git
        openssl
        coreutils
      ];
    })
  ];

  meta = {
    description = "Operational helpers from forge-bot's contrib directory";
    platforms = lib.platforms.linux;
  };
}
