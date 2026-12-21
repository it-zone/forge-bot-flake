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
  # the unit environment (EnvironmentFile) so tokens never enter the store,
  # and install the result 0600 for the host user.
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
      shift 2
      owner=()
      if [ "$#" -ge 2 ] && [ "$(id -u)" = 0 ]; then
        owner=(-o "$1" -g "$2")
      fi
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
      install "''${owner[@]}" -m 0600 "$tmp" "$dest"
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
  # there instead of asking for a manual `fj auth add-token` per account.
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

  fjCommands = lib.concatLists (
    lib.mapAttrsToList (
      name: user:
      lib.optional (cfg.fj.tokenEnv != null)
        "${fjLogin}/bin/forge-bot-fj-login ${name} ${user.home} ${lib.escapeShellArg fjHost} ${cfg.fj.tokenEnv}"
    ) cfg.hostUsers
  );

  # Files pi reads from the agent directory of the account it runs as.
  piCommands = lib.concatLists (
    lib.mapAttrsToList (
      name: user:
      let
        agentDir = "${user.home}/.pi/agent";
        install = "${pkgs.coreutils}/bin/install";
      in
      lib.optional (
        cfg.pi.settings != { }
        || cfg.pi.models != { }
        || cfg.pi.mcpServers != { }
        || cfg.pi.skills != { }
        || cfg.pi.authFile != null
      ) "${install} -d -o ${name} -g ${name} -m 0700 ${agentDir}"
      ++ lib.optional (
        cfg.pi.skills != { }
      ) "${install} -d -o ${name} -g ${name} -m 0700 ${agentDir}/skills"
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
                "${install} -d -o ${name} -g ${name} -m 0700 ${dir}"
                "${install} -o ${name} -g ${name} -m 0600 ${pkgs.writeText "skill-${storeName}.md" source} ${dir}/SKILL.md"
              ]
          )
        ) cfg.pi.skills
      )
      ++ lib.optional (
        cfg.pi.settings != { }
      ) "${install} -o ${name} -g ${name} -m 0600 ${piSettings} ${agentDir}/settings.json"
      ++ lib.optional (
        cfg.pi.models != { }
      ) "${install} -o ${name} -g ${name} -m 0600 ${piModels} ${agentDir}/models.json"
      ++ lib.optional (
        cfg.pi.mcpServers != { }
      ) "${piMcpRender}/bin/forge-bot-pi-mcp ${piMcp} ${agentDir}/mcp.json ${name} ${name}"
      ++ lib.optional (
        cfg.pi.authFile != null
      ) "${install} -o ${name} -g ${name} -m 0600 ${cfg.pi.authFile} ${agentDir}/auth.json"
    ) cfg.hostUsers
  );

  # systemd StateDirectory is relative to /var/lib.
  stateDirectory =
    if lib.hasPrefix "/var/lib/" cfg.stateDir then lib.removePrefix "/var/lib/" cfg.stateDir else null;
in
{
  options.services.forge-bot = {
    enable = mkEnableOption "forge-bot, a forge @mention bridge that runs coding agents";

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
        `config.example.toml`). Secrets (`FORGEJO_TOKEN`,
        `FORGEJO_WEBHOOK_SECRET`, …) do not belong here: the generated file is
        world-readable in the Nix store. Use {option}`environmentFile`.
      '';
    };

    configFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Use an existing TOML file instead of {option}`settings`. It must be
        readable by the service (root).
      '';
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = ''
        Extra environment variables for the service. They are visible in the
        unit, so keep secrets in {option}`environmentFile` instead.
      '';
    };

    debug = mkEnableOption ''
      debug logging: sets `RUST_LOG=forge_bot=debug` unless
      {option}`environment` already defines `RUST_LOG`
    '';

    environmentFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        File with secrets and overrides in `KEY=value` form, loaded by systemd
        (`EnvironmentFile`): `FORGEJO_TOKEN=…`,
        `FORGEJO_WEBHOOK_SECRET=…`, `FORGE_BOT_ADMIN_TOKEN=…`.

        Do not put it in the Nix store. Point this at a runtime path, e.g. a
        sops-nix or agenix secret.
      '';
    };

    stateDir = mkOption {
      type = types.str;
      default = "/var/lib/forge-bot";
      description = ''
        Persistent gateway state. The session directory
        (`FORGE_BOT_SESSION_DIR`) is `stateDir/state`. When it is under
        `/var/lib` it is managed with systemd's `StateDirectory`.
      '';
    };

    hostUsers = mkOption {
      type = types.attrsOf (
        types.submodule (
          { name, ... }: {
            options = {
              home = mkOption {
                type = types.str;
                default = "/home/${name}";
                description = "Home directory of the account.";
              };
              shell = mkOption {
                type = types.package;
                default = pkgs.bash;
                description = "Login shell of the account.";
              };
              extraGroups = mkOption {
                type = types.listOf types.str;
                default = [ ];
                description = "Additional groups of the account.";
              };
            };
          }
        )
      );
      default = { };
      description = ''
        Non-root Linux accounts that agents run as, i.e. every
        `[users.*].host_user` in the configuration. Each is created as a
        system user with its own home directory.
      '';
    };

    extraPackages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      description = ''
        Agent CLIs (`codex`, `claude`, …) and other tools added to the service
        `PATH`. `git` is always available.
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
        ingester and needs no webhook secret, for deployments without Forgejo
        webhooks.
      '';
    };

    fj = mkOption {
      default = { };
      description = ''
        Login for `fj` (forgejo-cli), the forge CLI the agent prompt tells
        agents to use. When {option}`fj.tokenEnv` is set, each account's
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
        Pi coding-agent configuration written into the agent directory
        (`~/.pi/agent`) of every account in {option}`hostUsers` before the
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
                  "/var/lib/forge-bot"
                ];
              };
            };
            description = ''
              MCP servers written to the `mcpServers` object of `mcp.json` in
              the agent directory (`~/.pi/agent`). Each entry is a stdio
              server (`command`, `args`, `env`) or a streamable HTTP server
              (`url`, `headers`). The server commands must be on the service
              `PATH` (see {option}`extraPackages`).

              The template is generated into the Nix store, but `''${VAR}`
              references are rendered from the service environment when the
              unit starts: keep the values in {option}`environmentFile` so
              secrets do not enter the store. The rendered file is installed
              `0600` for the host user.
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
              Skills installed as `~/.pi/agent/skills/<name>` for every
              account in {option}`hostUsers`. A string is written as the
              skill's `SKILL.md`; a path (or a single-line absolute path
              string) is symlinked as the whole skill directory, so it can
              bundle scripts, references and assets. Skills use the Agent
              Skills format (see <https://agentskills.io/specification>): pi
              advertises each skill by name and description and loads it only
              when the task matches.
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

      users.users = lib.mapAttrs (name: user: {
        isSystemUser = true;
        group = name;
        home = user.home;
        shell = user.shell;
        createHome = true;
        extraGroups = user.extraGroups;
      }) cfg.hostUsers;

      users.groups = lib.mapAttrs (_: _: { }) cfg.hostUsers;
    })

    (mkIf (cfg.enable && cfg.package != null) {
      systemd.services.forge-bot = {
        description = "forge-bot - forge @mention bridge";
        documentation = [ "https://github.com/AgentaaU/forge-bot" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        wantedBy = [ "multi-user.target" ];

        # forgejo-cli provides `fj`, which the agent prompt tells agents to
        # use for forge access. It authenticates from the host user's
        # ~/.local/share/forgejo-cli/keys.json (`fj auth add-token`, or
        # `fj.tokenEnv` to write it from the bot token).
        path = [
          pkgs.git
          pkgs.forgejo-cli
          # Agent CLIs run their shell tool through `sh -c`; without a shell
          # on PATH every bash tool call fails and agents cannot use `fj`.
          pkgs.bash
          cfg.package
        ]
        ++ cfg.extraPackages;

        environment = {
          FORGE_BOT_SESSION_DIR = "${cfg.stateDir}/state";
        }
        // lib.optionalAttrs cfg.debug { RUST_LOG = "forge_bot=debug"; }
        // cfg.environment;

        serviceConfig = {
          Type = "simple";
          ExecStart = "${cfg.package}/bin/forge-bot --config ${configPath} ${cfg.subcommand}";
          ExecStartPre =
            piCommands
            ++ fjCommands
            ++ (
              lib.optional cfg.preStartCheck "${cfg.package}/bin/forge-bot --config ${configPath} check"
              ++ lib.optional (stateDirectory == null) "${pkgs.coreutils}/bin/mkdir -p ${cfg.stateDir}/state"
            );
          WorkingDirectory = cfg.stateDir;
          EnvironmentFile = lib.mkIf (cfg.environmentFile != null) cfg.environmentFile;
          Restart = "on-failure";
          RestartSec = 5;
          UMask = "0077";

          # The gateway runs as root: it forks every agent and drops to the
          # configured host_user, moving each run into its own cgroup v2.
          Delegate = true;
          NoNewPrivileges = true;
          ProtectSystem = "full";
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          RestrictSUIDSGID = true;
          RestrictRealtime = true;
          LockPersonality = true;

          # Deliberately unset: ProtectHome (agent checkouts live in user
          # homes), PrivateTmp (agents share /tmp with the gateway) and
          # ProtectControlGroups (the gateway creates per-run cgroups).
        }
        // lib.optionalAttrs (stateDirectory != null) {
          StateDirectory = stateDirectory;
        };
      };
    })
  ];
}
