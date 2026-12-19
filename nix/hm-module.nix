{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.forge-bot;
  inherit (lib)
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    types
    ;

  toml = pkgs.formats.toml { };
  json = pkgs.formats.json { };
  generatedConfig = toml.generate "forge-bot.toml" cfg.settings;
  configPath = if cfg.configFile != null then cfg.configFile else generatedConfig;

  piSettings = json.generate "pi-settings.json" cfg.pi.settings;
  piModels = json.generate "pi-models.json" cfg.pi.models;

  # Files pi reads from the agent directory of the user service.
  piCommands =
    let
      agentDir = "${config.home.homeDirectory}/.pi/agent";
      install = "${pkgs.coreutils}/bin/install";
    in
    lib.optional (
      cfg.pi.settings != { } || cfg.pi.models != { } || cfg.pi.authFile != null
    ) "${install} -d -m 0700 ${agentDir}"
    ++ lib.optional (
      cfg.pi.settings != { }
    ) "${install} -m 0600 ${piSettings} ${agentDir}/settings.json"
    ++ lib.optional (cfg.pi.models != { }) "${install} -m 0600 ${piModels} ${agentDir}/models.json"
    ++ lib.optional (
      cfg.pi.authFile != null
    ) "${install} -m 0600 ${cfg.pi.authFile} ${agentDir}/auth.json";
in
{
  options.services.forge-bot = {
    enable = mkEnableOption "forge-bot as a systemd user service";

    package = mkOption {
      type = types.nullOr types.package;
      default = pkgs.forge-bot or null;
      defaultText = lib.literalExpression "pkgs.forge-bot";
      description = ''
        The forge-bot package to run. `pkgs.forge-bot` only exists when this
        flake's overlay is applied; otherwise set it to
        `inputs.forge-bot-flake.packages.''${pkgs.stdenv.hostPlatform.system}.default`.
      '';
    };

    settings = mkOption {
      type = toml.type;
      default = { };
      description = ''
        forge-bot configuration, serialized as TOML (see the upstream
        `config.example.toml`). Secrets do not belong here: the generated file
        is world-readable in the Nix store. Use {option}`environmentFile`.
      '';
    };

    configFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Use an existing TOML file instead of {option}`settings`.
      '';
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = ''
        Extra environment variables for the user service. Keep secrets in
        {option}`environmentFile` instead.
      '';
    };

    environmentFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        File with secrets and overrides in `KEY=value` form, loaded by systemd
        (`EnvironmentFile`). Do not put it in the Nix store.
      '';
    };

    debug = mkEnableOption ''
      debug logging: sets `RUST_LOG=forge_bot=debug` unless
      {option}`environment` already defines `RUST_LOG`
    '';

    stateDir = mkOption {
      type = types.str;
      default = "${config.xdg.stateHome}/forge-bot";
      description = ''
        Persistent gateway state. The session directory
        (`FORGE_BOT_SESSION_DIR`) is `stateDir/state`.
      '';
    };

    preStartCheck = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Run `forge-bot --config … check` before starting, so configuration
        errors show up in the journal instead of a restart loop.
      '';
    };

    subcommand = mkOption {
      type = types.enum [
        "serve"
        "poll"
      ];
      default = "serve";
      description = ''
        forge-bot subcommand to run. `serve` runs the webhook server (plus the
        poller when `[poller] enabled` is set); `poll` runs only the polling
        ingester and needs no webhook secret.
      '';
    };

    pi = mkOption {
      default = { };
      description = ''
        Pi coding-agent configuration written into `~/.pi/agent` before the
        service starts. forge-bot itself does not configure pi's provider or
        model.
      '';
      type = types.submodule {
        options = {
          settings = mkOption {
            type = json.type;
            default = { };
            description = ''
              Content of `settings.json`, e.g.
              `{ defaultProvider = "anthropic"; defaultModel = "claude-sonnet-4-5"; }`.
            '';
          };
          models = mkOption {
            type = json.type;
            default = { };
            description = ''
              Content of `models.json`: extra providers, endpoints and model
              metadata.
            '';
          };
          authFile = mkOption {
            type = types.nullOr types.path;
            default = null;
            description = ''
              Runtime secret file whose content is pi's `auth.json` (API keys
              or OAuth tokens, normally produced by `pi /login`). It is copied
              to `auth.json` with mode 0600, so the credential never enters the
              Nix store.
            '';
          };
        };
      };
    };
  };

  config = mkMerge [
    (mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.package != null;
          message = ''
            services.forge-bot.package is not set. Apply the forge-bot overlay
            or set it to inputs.forge-bot-flake.packages.<system>.default.
          '';
        }
        {
          assertion = cfg.configFile != null || cfg.settings != { };
          message = "services.forge-bot needs either settings or configFile.";
        }
      ];
    })

    (mkIf (cfg.enable && cfg.package != null) {
      systemd.user.services.forge-bot = {
        Unit = {
          Description = "forge-bot - forge @mention bridge";
          Documentation = [ "https://github.com/AgentaaU/forge-bot" ];
          Wants = [ "network-online.target" ];
          After = [ "network-online.target" ];
        };

        Service = {
          ExecStart = "${cfg.package}/bin/forge-bot --config ${configPath} ${cfg.subcommand}";
          ExecStartPre =
            piCommands
            ++ [
              "${pkgs.coreutils}/bin/mkdir -p ${cfg.stateDir}/state"
            ]
            ++ lib.optional cfg.preStartCheck "${cfg.package}/bin/forge-bot --config ${configPath} check";
          WorkingDirectory = config.home.homeDirectory;
          Restart = "on-failure";
          RestartSec = 5;
          UMask = "0077";
          Environment = lib.mapAttrsToList (name: value: "${name}=${value}") (
            {
              FORGE_BOT_SESSION_DIR = "${cfg.stateDir}/state";
            }
            // lib.optionalAttrs cfg.debug { RUST_LOG = "forge_bot=debug"; }
            // cfg.environment
          );
          EnvironmentFile = lib.mkIf (cfg.environmentFile != null) [ cfg.environmentFile ];
        };

        Install.WantedBy = [ "default.target" ];
      };
    })
  ];
}
