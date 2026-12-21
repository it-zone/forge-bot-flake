# forge-bot-flake

Nix flake for [forge-bot](https://github.com/AgentaaU/forge-bot): a Rust
package, a NixOS module and a home-manager module that replace forge-bot's
FHS-style installer (`contrib/install-system.sh`, `/etc/forge-bot`,
`/usr/local/bin`, `/var/lib`, `/var/log`, hand-written systemd unit, runtime
`useradd`).

## Outputs

| Output | Contents |
| --- | --- |
| `packages.<system>.default`, `.forge-bot` | forge-bot built from source |
| `packages.<system>.forge-bot-tools` | `forge-bot-detect-repo`, `forge-bot-register-webhook`, `forge-bot-test-webhook` with their runtime dependencies |
| `packages.<system>.pi` | the `pi` coding agent from [llm-agents.nix](https://github.com/numtide/llm-agents.nix) |
| `overlays.default` | adds `pkgs.forge-bot`, `pkgs.forge-bot-tools` and `pkgs.pi` |
| `nixosModules.default` | `services.forge-bot` (system service) |
| `homeModules.default` | `services.forge-bot` (systemd user service) |
| `devShells.<system>.default` | Rust toolchain |
| `formatter.<system>` | `nixfmt` |

The source is taken from this repository when a `Cargo.toml` sits at its root;
until then it comes from the `forge-bot` flake input
(`github:AgentaaU/forge-bot`).

## NixOS

```nix
{
  inputs.forge-bot-flake.url = "github:it-zone/forge-bot-flake";

  outputs = { nixpkgs, forge-bot-flake, ... }: {
    nixosConfigurations.host = nixpkgs.lib.nixosSystem {
      modules = [
        forge-bot-flake.nixosModules.default
        ({ config, pkgs, ... }: {
          nixpkgs.overlays = [ forge-bot-flake.overlays.default ];

          services.forge-bot = {
            enable = true;

            # "serve" waits for Forgejo webhooks; "poll" only pulls from
            # Forgejo (no webhook secret or open port needed).
            subcommand = "serve";

            # One account per [users.*].host_user value.
            hostUsers.agent = { };

            # Agent CLIs available to the service. pi-rpc runs `pi --mode rpc`;
            # pi comes from llm-agents.nix, re-exported by this flake
            # (`pkgs.pi` here through the overlay).
            extraPackages = [ pkgs.pi ];

            # Secrets, never in the store. Point this at a runtime path,
            # e.g. a sops-nix/agenix secret or an EnvironmentFile you manage.
            environmentFile = config.sops.secrets."forge-bot/env".path;

            # Pi provider/model defaults and credentials. auth.json is
            # installed from a runtime secret (the output of `pi /login`).
            pi.settings = {
              defaultProvider = "anthropic";
              defaultModel = "claude-sonnet-4-5";
            };
            # pi.authFile = config.sops.secrets."pi/auth".path;

            settings = {
              bind = "127.0.0.1:8080";
              mention = "@agent";
              agent_sequence = [ "pi-rpc" ];

              forgejo = {
                base_url = "http://127.0.0.1:3000";
                bot_username = "forge-bot";
              };

              users.forge-bot = {
                role = "default";
                host_user = "agent";
              };

              policy = {
                allowed_users = [ "admin" ];
                allowed_repos = [ "org/repo" ];
              };

              workspace.enabled = true;

              # Long-lived Pi RPC agent pool: keeps `pi --mode rpc`
              # processes alive and reuses idle ones.
              pi_rpc = {
                command = "pi";
                idle_ttl_secs = 900;
                timeout_secs = 0; # 0 = no wall-clock limit
                approve = true;
                no_session = false;
                session_per_conversation = true;
              };
            };
          };
        })
      ];
    };
  };
}
```

Without the overlay, set the package explicitly:

```nix
services.forge-bot.package =
  forge-bot-flake.packages.${pkgs.stdenv.hostPlatform.system}.default;
```

`FORGEJO_TOKEN`, `FORGEJO_WEBHOOK_SECRET` and other secrets go in the
environment file (`KEY=value` per line); environment variables override the
corresponding TOML keys.

Every `[users.<id>]` can take its own token from the same file as
`FORGEJO_TOKEN_<LOGIN>` (the effective login upper-cased, non-alphanumerics
replaced by `_`, e.g. `FORGEJO_TOKEN_AAA` or
`FORGEJO_TOKEN_BIMBOT_REVIEWER`). An explicit `[users.<id>].token` wins over
the environment; the default user still falls back to `FORGEJO_TOKEN`.

### Options

| Option | Default | Meaning |
| --- | --- | --- |
| `enable` | `false` | Run forge-bot as a system service |
| `package` | `pkgs.forge-bot` (with the overlay) | Package to run |
| `settings` | `{ }` | TOML configuration, generated into the store |
| `configFile` | `null` | Use an existing TOML file instead of `settings` |
| `environment` | `{ }` | Non-secret environment variables |
| `environmentFile` | `null` | systemd `EnvironmentFile` for secrets |
| `debug` | `false` | Set `RUST_LOG=forge_bot=debug` (an explicit `RUST_LOG` in `environment` wins) |
| `stateDir` | `/var/lib/forge-bot` | Gateway state (session dir is `stateDir/state`) |
| `hostUsers` | `{ }` | System accounts for `[users.*].host_user` |
| `extraPackages` | `[ ]` | Extra `PATH` entries (agent CLIs); `git` and `fj` are always there |
| `preStartCheck` | `true` | Run `forge-bot … check` as `ExecStartPre` |
| `subcommand` | `"serve"` | `serve` (webhooks) or `poll` (polling only, no webhook secret) |
| `pi.settings` | `{ }` | `~/.pi/agent/settings.json` (pi provider/model defaults) |
| `pi.models` | `{ }` | `~/.pi/agent/models.json` (extra providers/endpoints) |
| `pi.mcpServers` | `{ }` | `mcpServers` object of `~/.pi/agent/mcp.json` (MCP servers available to the agent) |
| `pi.skills` | `{ }` | Skills installed as `~/.pi/agent/skills/<name>`: `SKILL.md` text or a directory path |
| `pi.authFile` | `null` | Runtime secret copied to `~/.pi/agent/auth.json` (0600, never in the store) |
| `fj.host` | `settings.forgejo.base_url` | Forgejo host agents use with `fj` |
| `fj.tokenEnv` | `null` | Environment variable (e.g. `FORGEJO_TOKEN`) written to each account's `fj` login; `null` disables it |

### How the FHS layout maps

| Upstream | NixOS module |
| --- | --- |
| `/usr/local/bin/forge-bot` | `services.forge-bot.package` (store path) |
| `/etc/forge-bot/forge-bot.toml` | `settings` / `configFile` |
| `/etc/forge-bot/forge-bot.env` | `environment` / `environmentFile` |
| `/etc/systemd/system/forge-bot.service` | `systemd.services.forge-bot` |
| `/var/lib/forge-bot` | `stateDir` (`StateDirectory`) |
| `/var/log/forge-bot/forge-bot.log` | journald: `journalctl -u forge-bot` |
| `useradd` for `[users.*].host_user` | `hostUsers` |
| `fj` (forgejo-cli) for agents | always on the service `PATH` (`forgejo-cli`); login from `fj.tokenEnv` |
| `contrib/register-webhook.sh` etc. | `forge-bot-tools` |

## Pi agent (`pi_rpc`)

`pi-rpc` keeps `pi --mode rpc` subprocesses alive and reuses them for later
requests; `[session] workers` caps the total number of live agents. The `pi`
binary comes from [llm-agents.nix](https://github.com/numtide/llm-agents.nix)
and is re-exported here as `packages.<system>.pi` (or `pkgs.pi` with the
overlay); add it to `extraPackages`.

| Key | Default | Meaning |
| --- | --- | --- |
| `command` | `"pi"` | `pi` executable to run |
| `args` | `[ ]` | Extra arguments after `--mode rpc` |
| `idle_ttl_secs` | `900` | Kill an unused agent after this many seconds |
| `timeout_secs` | `0` | Wall-clock limit per request; `0` disables it |
| `approve` | `true` | Pass `--approve` (trust project-local files) |
| `no_session` | `false` | Disable pi session persistence (`--no-session`) |
| `session_per_conversation` | `true` | Keep one backend session per conversation |
| `env` | `{ }` | Extra environment variables for spawned agents |

forge-bot does not configure pi's provider, model or credentials: pi reads the
`~/.pi/agent` directory of the account it runs as. Pin them with
`services.forge-bot.pi.settings` (e.g. `defaultProvider`, `defaultModel`),
`pi.models` for extra endpoints, `pi.mcpServers` for MCP servers, `pi.skills`
for reusable agent instructions, and `pi.authFile` to install `auth.json` from
a runtime secret (the output of `pi /login`, kept out of the store). A
`[users.*].agent_model` is appended as `--model`.

`auth.json` is a JSON object keyed by provider ID, normally written by
`pi /login`:

```json
{
  "anthropic": {
    "type": "api_key",
    "key": "sk-ant-..."
  },
  "opencode": {
    "type": "api_key",
    "key": "sk-..."
  }
}
```

Provider IDs match the ones pi uses in `--model` (e.g. `anthropic`, `openai`,
`opencode`, `opencode-go`). A `key` may also be a `!command` that pi runs to
fetch the secret from a password manager at runtime.

### MCP servers

Give the agent extra tools by declaring MCP servers; they are written to
`~/.pi/agent/mcp.json` and exposed by pi as tools and resources:

```nix
services.forge-bot.pi.mcpServers = {
  # stdio server
  filesystem = {
    command = "npx";
    args = [ "-y" "@modelcontextprotocol/server-filesystem" "/var/lib/forge-bot" ];
  };
  # streamable HTTP server; ''${DOCS_TOKEN} stays literal in Nix and is
  # filled in from the service environment at start
  docs = {
    url = "https://example.com/mcp";
    headers.Authorization = "Bearer ''${DOCS_TOKEN}";
  };
};
```

Notes:

- Server commands must be on the service `PATH`: add their packages (here
  `npx`) with `extraPackages`.
- `''${VAR}` references are rendered from the unit environment when the
  service starts, so keep the value in `environmentFile` (`DOCS_TOKEN=…`): the
  secret never enters the store. The rendered `mcp.json` is installed `0600`
  for the host user; an unset variable is left empty with a warning in the
  journal. Escape the reference as `''${VAR}` in Nix source.
- forge-bot writes the user-level file. A project-level `.pi/mcp.json` in the
  agent workspace is read by pi as well (it needs project trust, which
  `approve = true` grants) and overrides entries with the same name - but it
  is not rendered, so keep secrets out of it.

### Skills

Skills are reusable instruction bundles pi loads on demand (Agent Skills
format). Write the `SKILL.md` directly in the configuration - it is installed
for every host user:

```nix
services.forge-bot.pi.skills.code-review = ''
  ---
  name: code-review
  description: Review Forgejo repositories and pull requests. Use when asked to review code.
  ---

  # Code review

  - Anchor every finding to `path:line` and quote the relevant lines in a
    fenced block.
  - Order findings by severity and finish with a short overall assessment.
  - Post the result with `fj`; mention users only when a human decision is
    needed.
'';
```

A directory path works too, and is symlinked as the whole skill so it can
bundle scripts, references and assets next to its `SKILL.md`:

```nix
services.forge-bot.pi.skills.pdf-tools = ./skills/pdf-tools;
```

Notes:

- Inline text is installed as `~/.pi/agent/skills/<name>/SKILL.md`; a path
  (or a single-line absolute path string) is symlinked as
  `~/.pi/agent/skills/<name>`. Project skills in `.pi/skills/` of the
  workspace are read by pi as well.
- pi only advertises each skill's name and description; the full instructions
  are loaded when the task matches, or forced with `/skill:name`.
- `pi.settings.skills` can list additional skill files or directories.

#### Skills from a forge mention

forge-bot passes the text after the mention to pi as the prompt, and pi
expands skill commands in prompts (`/skill:name`). So a mention either relies
on automatic selection - pi sees every skill's name and description and loads
the matching one - or forces a skill explicitly:

```text
@reviewer /skill:code-review review this repo
```

The expanded skill instructions then apply to that run, together with the
rest of the mention text.

### Custom OpenAI-compatible endpoint

Point pi at any OpenAI-compatible server (Ollama, LM Studio, vLLM, SGLang, a
proxy) by adding a provider with `pi.models`:

```nix
services.forge-bot.pi = {
  settings = {
    defaultProvider = "local";
    defaultModel = "qwen2.5-coder";
  };
  models.providers.local = {
    baseUrl = "http://127.0.0.1:11434/v1";
    # openai-completions, openai-responses, anthropic-messages or google-generative-ai
    api = "openai-completions";
    models = [
      {
        id = "qwen2.5-coder";
        name = "Qwen 2.5 Coder";
        contextWindow = 131072;
        maxTokens = 8192;
      }
    ];
  };
};
```

Authenticate the provider through `pi.authFile`, using the same provider ID in
`auth.json`:

```json
{ "local": { "type": "api_key", "key": "sk-..." } }
```

Notes:

- Environment variables do not reach pi: forge-bot starts agents with a
  scrubbed environment, so `$ENV` interpolation and provider env vars (such as
  `OPENAI_API_KEY`) have no effect. Use `pi.authFile` or a `!command` key.
- Do not put secrets in `pi.models`: the generated JSON lives in the
  world-readable Nix store.
- `[users.*].agent_model` is appended as `--model` and overrides the defaults
  per user (e.g. `agent_model = "local/qwen2.5-coder"`).
- Set `authHeader = true` if the endpoint expects `Authorization: Bearer`.
- To route a built-in provider through a proxy, set only its `baseUrl`.

## home-manager

```nix
({ config, pkgs, ... }: {
  imports = [ forge-bot-flake.homeModules.default ];

  services.forge-bot = {
    enable = true;
    # The user service is usually run in polling-only mode.
    subcommand = "poll";
    package = forge-bot-flake.packages.${pkgs.stdenv.hostPlatform.system}.default;
    settings = { /* … */ };
    environmentFile = "${config.xdg.configHome}/forge-bot/env";
  };
})
```

The home-manager module runs forge-bot as a **user** service. That is fine for
`poll`-style or single-account use, but the full multi-user mode (dropping to
`[users.*].host_user`, per-run cgroups) needs the root-run NixOS service.

## Checking the configuration

```sh
forge-bot --config /path/to/forge-bot.toml check
systemctl status forge-bot
journalctl -u forge-bot -f
```
