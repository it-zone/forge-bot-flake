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

  # A skill entry is either a directory path (which may bundle scripts,
  # references and assets) or the SKILL.md text itself.
  isSkillDir =
    value:
    builtins.isPath value
    || (builtins.isString value && lib.hasPrefix "/" value && !lib.hasInfix "\n" value);
  generatedConfig = toml.generate "forge-bot.toml" cfg.settings;
  configPath = if cfg.configFile != null then cfg.configFile else generatedConfig;

  piSettings = json.generate "pi-settings.json" cfg.pi.settings;
  piModels = json.generate "pi-models.json" cfg.pi.models;
  piMcp = json.generate "pi-mcp.json" { mcpServers = cfg.pi.mcpServers; };

  # mcp.json may reference secrets as ${VAR}. Render it at service start from
  # the unit environment (EnvironmentFile) so tokens never enter the store.
  piMcpRender = pkgs.writeShellApplication {
    name = "forge-bot-pi-mcp";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gettext
      pkgs.gnugrep
      pkgs.gnused
    ];
    text = ''
      set -eu
      template=$1 dest=$2
      names=$(grep -oE '[$][{][A-Za-z_][A-Za-z0-9_]*[}]' "$template" | sort -u | sed 's/[{}]//g' | tr '\n' ' ') || true
      for name in $names; do
        var="''${name#\$}"
        if [ -z "''${!var:-}" ]; then
          echo "forge-bot-pi-mcp: $var is unset; it will be empty in $dest" >&2
        fi
      done
      tmp=$(mktemp)
      trap 'rm -f "$tmp"' EXIT
      envsubst "$names" < "$template" > "$tmp"
      install -m 0600 "$tmp" "$dest"
    '';
  };

  # Host key fj uses in keys.json: no scheme, no default port, no path.
  fjHostRaw = if cfg.fj.host != null then cfg.fj.host else cfg.settings.forgejo.base_url or "";
  fjHost =
    let
      noScheme = lib.removePrefix "https://" (lib.removePrefix "http://" fjHostRaw);
      hostPort = lib.head (lib.splitString "/" noScheme);
    in
    if lib.hasPrefix "https://" fjHostRaw then
      lib.removeSuffix ":443" hostPort
    else if lib.hasPrefix "http://" fjHostRaw then
      lib.removeSuffix ":80" hostPort
    else
      hostPort;

  # fj (forgejo-cli) keeps its logins in keys.json. Write the bot token
  # there instead of asking for a manual `fj auth add-token`.
  fjLogin = pkgs.writeShellApplication {
    name = "forge-bot-fj-login";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      set -eu
      user=$1 home=$2 host=$3 token_var=$4
      token=''${!token_var:-}
      if [ -z "$token" ]; then
        echo "forge-bot-fj-login: $token_var is unset; skipping the fj login" >&2
        exit 0
      fi
      dir=$home/.local/share/forgejo-cli
      keys=$dir/keys.json
      owner=()
      if [ "$(id -u)" = 0 ]; then
        owner=(-o "$user" -g "$user")
      fi
      install -d "''${owner[@]}" -m 0700 "$dir"
      tmp=$(mktemp)
      trap 'rm -f "$tmp"' EXIT
      if [ -s "$keys" ]; then
        jq --arg host "$host" --arg token "$token" \
          '.hosts[$host] = {type: "Application", token: $token}' "$keys" > "$tmp"
      else
        jq -n --arg host "$host" --arg token "$token" \
          '{hosts: {($host): {type: "Application", token: $token}}, aliases: {}, default_ssh: []}' > "$tmp"
      fi
      install "''${owner[@]}" -m 0600 "$tmp" "$keys"
    '';
  };

  fjCommands =
    lib.optional (cfg.fj.tokenEnv != null)
      "${fjLogin}/bin/forge-bot-fj-login ${config.home.username} ${config.home.homeDirectory} ${lib.escapeShellArg fjHost} ${cfg.fj.tokenEnv}";

  # Files pi reads from the agent directory of the user service.
  piCommands =
    let
      agentDir = "${config.home.homeDirectory}/.pi/agent";
      install = "${pkgs.coreutils}/bin/install";
    in
    lib.optional (
      cfg.pi.settings != { }
      || cfg.pi.models != { }
      || cfg.pi.mcpServers != { }
      || cfg.pi.skills != { }
      || cfg.pi.authFile != null
    ) "${install} -d -m 0700 ${agentDir}"
    ++ lib.optional (cfg.pi.skills != { }) "${install} -d -m 0700 ${agentDir}/skills"
    ++ lib.concatLists (
      lib.mapAttrsToList (
        skill: source:
        let
          dir = lib.escapeShellArg "${agentDir}/skills/${skill}";
          storeName = builtins.replaceStrings [ " " "/" ] [ "-" "-" ] skill;
        in
        # Drop a previous symlink or generated directory first: the module
        # owns this path.
        [ "${pkgs.coreutils}/bin/rm -rf ${dir}" ]
        ++ (
          if isSkillDir source then
            [ "${pkgs.coreutils}/bin/ln -sfn ${lib.escapeShellArg (toString source)} ${dir}" ]
          else
            [
              "${install} -d -m 0700 ${dir}"
              "${install} -m 0600 ${pkgs.writeText "skill-${storeName}.md" source} ${dir}/SKILL.md"
            ]
        )
      ) cfg.pi.skills
    )
    ++ lib.optional (
      cfg.pi.settings != { }
    ) "${install} -m 0600 ${piSettings} ${agentDir}/settings.json"
    ++ lib.optional (cfg.pi.models != { }) "${install} -m 0600 ${piModels} ${agentDir}/models.json"
    ++ lib.optional (
      cfg.pi.mcpServers != { }
    ) "${piMcpRender}/bin/forge-bot-pi-mcp ${piMcp} ${agentDir}/mcp.json"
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

    fj = mkOption {
      default = { };
      description = ''
        Login for `fj` (forgejo-cli), the forge CLI the agent prompt tells
        agents to use. When {option}`fj.tokenEnv` is set,
        `~/.local/share/forgejo-cli/keys.json` is written from that environment
        variable before the service starts.
      '';
      type = types.submodule {
        options = {
          host = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = ''
              Forgejo host, e.g. `https://git.it-zone.org`. Defaults to
              `settings.forgejo.base_url`.
            '';
          };
          tokenEnv = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = ''
              Name of the environment variable holding the token, usually
              `FORGEJO_TOKEN` from {option}`environmentFile`. `null` disables
              the login.
            '';
          };
        };
      };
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
          mcpServers = mkOption {
            type = json.type;
            default = { };
            example = {
              filesystem = {
                command = "npx";
                args = [
                  "-y"
                  "@modelcontextprotocol/server-filesystem"
                  "."
                ];
              };
            };
            description = ''
              MCP servers written to the `mcpServers` object of `mcp.json` in
              `~/.pi/agent`. Each entry is a stdio server (`command`, `args`,
              `env`) or a streamable HTTP server (`url`, `headers`).

              The template is generated into the Nix store, but `''${VAR}`
              references are rendered from the service environment when the
              unit starts: keep the values in {option}`environmentFile` so
              secrets do not enter the store. The rendered file is installed
              `0600`.
            '';
          };
          skills = mkOption {
            type = types.attrsOf (types.either types.path types.lines);
            default = { };
            example = {
              code-review = ''
                ---
                name: code-review
                description: Review code and pull requests.
                ---
                Quote the reviewed lines and cite path:line.
              '';
              pdf-tools = ./skills/pdf-tools;
            };
            description = ''
              Skills installed as `~/.pi/agent/skills/<name>`. A string is
              written as the skill's `SKILL.md`; a path (or a single-line
              absolute path string) is symlinked as the whole skill
              directory, so it can bundle scripts, references and assets.
              Skills use the Agent Skills format (see
              <https://agentskills.io/specification>): pi advertises each
              skill by name and description and loads it only when the task
              matches.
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
        {
          assertion = cfg.fj.tokenEnv == null || fjHost != "";
          message = "services.forge-bot.fj.tokenEnv needs fj.host or settings.forgejo.base_url.";
        }
      ];
    })

    (mkIf (cfg.enable && cfg.package != null) {
      # `fj` for the agent: the prompt tells agents to use forgejo-cli, which
      # authenticates from ~/.local/share/forgejo-cli/keys.json.
      home.packages = [ pkgs.forgejo-cli ];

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
            ++ fjCommands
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
