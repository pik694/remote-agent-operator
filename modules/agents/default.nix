# A set of agent accounts. Each entry in `operator.agents` is one unprivileged
# Linux user = one Claude license = one `claude remote-control`, with its own
# checkout, GitHub token, egress rules and (optionally) rootless Docker. The
# module knows nothing about how the machine is accessed or monitored; see
# ../standalone for a complete box.
{ config, lib, pkgs, ... }:
let
  inherit (config.networking) hostName;
  inherit (config.operator) owner;

  agentModule =
    { name, config, ... }:
    {
      options = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Whether this agent account is created.";
        };

        user = lib.mkOption {
          type = lib.types.str;
          default = name;
          description = "Unprivileged account the agent runs as.";
        };

        uid = lib.mkOption {
          type = lib.types.int;
          description = ''
            Fixed uid, so the account's uid is stable across rebuilds and the
            egress and Docker rules keyed on it stay correct. Must be unique
            across agents on a host.
          '';
        };

        publicKey = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            SSH public key allowed to log in as this agent, or null for no
            direct login. Must be a dedicated key, never the admin's.
          '';
        };

        repo = {
          url = lib.mkOption {
            type = lib.types.str;
            description = "Git remote the agent works against, cloned on first boot.";
            example = "git@github.com:acme/widget.git";
          };

          directory = lib.mkOption {
            type = lib.types.str;
            default = lib.removeSuffix ".git" (baseNameOf config.repo.url);
            defaultText = lib.literalExpression "the repository name in repo.url";
            description = ''
              Checkout directory under the agent's home. It also names the
              per-repository SSH keys, so changing it after installation
              strands the existing keys.
            '';
          };
        };

        extraRepos = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                url = lib.mkOption {
                  type = lib.types.str;
                  description = "Git remote, cloned with the agent's own keys on first boot.";
                  example = "git@github.com:acme/gadget.git";
                };

                devShell = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = ''
                    A devShell of this checkout's own flake to run its claude
                    remote-control in, as claudeService.devShell does for the
                    main repository. Null runs it with the system's tools only.
                  '';
                };
              };
            }
          );
          default = { };
          example = lib.literalExpression ''{ gadget.url = "git@github.com:acme/gadget.git"; }'';
          description = ''
            Further repositories the same agent works in, keyed by their
            checkout directory under its home. Each is cloned with the main
            repository's keys, so the keys' GitHub account must reach it, and
            with claudeService enabled gets a Remote Control service of its
            own (`<user>-<directory>`) sharing the agent's account, network
            and memory limits, so it shows as an environment of its own.
          '';
        };

        git = {
          userName = lib.mkOption {
            type = lib.types.str;
            description = "Author name on the agent's commits.";
          };

          userEmail = lib.mkOption {
            type = lib.types.str;
            description = ''
              Author address on the agent's commits, and the identity its
              signing key is trusted for. Use a dedicated address.
            '';
          };
        };

        githubTokenFile = lib.mkOption {
          type = lib.types.path;
          description = ''
            File holding the bare GitHub token, readable by this agent. How it
            gets there is the deployment's business: sops-nix, agenix or a
            file placed by hand all work.
          '';
        };

        githubTokenEnvFile = lib.mkOption {
          type = lib.types.path;
          description = ''
            File holding `GH_TOKEN=<token>`, readable by this agent, loaded as
            the Claude service's EnvironmentFile. Point the unit that writes
            it at this agent's claude service so a rotated token restarts it.
          '';
        };

        docker = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Rootless Docker for this agent, so tests can start containers
              without the agent gaining root-equivalent access. Every agent
              with network.namespace gets a daemon of its own; at most one
              agent per host without a namespace may enable this (see
              docker.nix).
            '';
          };
        };

        egressFirewall = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Block this agent from reaching private network ranges, so a
              compromised session cannot touch the rest of the LAN. The
              tailnet and the public internet stay reachable.
            '';
          };
        };

        claudeService = {
          enable = lib.mkEnableOption "claude remote-control as a persistent service for this agent";

          capacity = lib.mkOption {
            type = lib.types.int;
            default = 4;
            description = "Concurrent sessions the service accepts.";
          };

          memoryHigh = lib.mkOption {
            type = lib.types.str;
            default = "5G";
            description = ''
              Soft memory limit; the service is throttled above it. Lower this
              when a host runs more than one agent.
            '';
          };

          memoryMax = lib.mkOption {
            type = lib.types.str;
            default = "6G";
            description = ''
              Hard memory limit; leave room for sshd, Nix builds and any other
              agents. Lower this when a host runs more than one agent.
            '';
          };

          devShell = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "agent";
            description = ''
              A devShell of the checkout's own flake to run claude
              remote-control in, so every session it starts gets the
              repository's toolchain on PATH (`nix develop <checkout>#<name>`).
              The environment is built when the service starts: a change to the
              flake reaches sessions after the next restart, and a flake that
              fails to evaluate keeps the service restarting until it is fixed.
              Null runs claude with the system's tools only.
            '';
          };

          permissionMode = lib.mkOption {
            type = lib.types.nullOr (
              lib.types.enum [
                "acceptEdits"
                "auto"
                "bypassPermissions"
                "default"
                "dontAsk"
                "plan"
              ]
            );
            default = null;
            example = "auto";
            description = ''
              Permission mode the sessions this service starts begin in, passed
              as `claude remote-control --permission-mode`; it outranks the
              agent's settings files. The Claude apps can switch a running
              session to any mode but `bypassPermissions`. Where auto mode
              isn't available, `auto` starts sessions in `default` instead.
              Null leaves the mode to the agent's settings files.
            '';
          };

          sandbox = {
            enable = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Run the Bash commands of every session this service starts in
                Claude Code's sandbox (bubblewrap): they write only to the
                session's worktree and TMPDIR, and reach the network only
                through Claude Code's proxy. A command the sandbox blocks can be
                retried outside it, where the permission mode decides. Passed as
                a settings file (`claude remote-control --settings`, Claude Code
                2.1.321 or later), which outranks every settings file but
                managed ones. It turns off the unit's ProtectKernelTunables and
                ProtectKernelLogs and makes ProtectHostname "private", so
                bubblewrap can mount /proc.
              '';
            };

            settings = lib.mkOption {
              type = (pkgs.formats.json { }).type;
              default = { };
              example = {
                failIfUnavailable = true;
                allowUnsandboxedCommands = false;
                network.allowedDomains = [
                  "github.com"
                  "registry.npmjs.org"
                ];
              };
              description = ''
                Claude Code `sandbox` settings, merged over the module's own:
                every Unix socket allowed (Docker, the Nix daemon), github.com
                and api.github.com reachable, the checkout's SSH keys readable
                and TMPDIR writable. A list given here replaces the module's
                list for that key.
              '';
            };
          };
        };

        network.namespace = {
          enable = lib.mkEnableOption ''
            a network namespace of the agent's own, reaching only the internet
            through the host, so host-level networks (LAN, the host's tailnet)
            stay out of its reach
          '';

          nameservers = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [
              "1.1.1.1"
              "9.9.9.9"
            ];
            description = ''
              Nameservers the agent's namespace resolves through, instead of
              the host's (which may be a tailnet or LAN resolver it cannot
              reach).
            '';
          };

          tailscale.enable = lib.mkEnableOption ''
            a tailscaled of the agent's own inside its namespace, so the agent
            can join a different tailnet than the host. Log it in once by hand:
            `sudo tailscale --socket=/run/<user>-tailscale/tailscaled.sock up`
          '';

          tailscale.authKeyFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              File holding a Tailscale auth key for the agent's tailnet, so its
              tailscaled logs in on its own. Used only while it is logged out.
            '';
          };

          tailscale.hostname = lib.mkOption {
            type = lib.types.str;
            default = lib.concatStringsSep "-" (
              [ hostName ] ++ lib.optional (owner != null) owner ++ [ "claude-agent" ]
            );
            defaultText = lib.literalExpression ''"<networking.hostName>-<operator.owner>-claude-agent"'';
            description = ''
              Name the agent's device gets in its tailnet, so its owner can find
              it among everyone else's.
            '';
          };

          tailscale.extraUpFlags = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "--advertise-tags=tag:agent" ];
            description = "Extra flags for the automatic `tailscale up`.";
          };
        };

        extraHomeConfig = lib.mkOption {
          type = lib.types.deferredModule;
          default = { };
          description = "Extra Home Manager configuration merged into this agent.";
        };
      };
    };
in
{
  imports = [
    ./users.nix
    ./docker.nix
    ./egress-firewall.nix
    ./checkout.nix
    ./claude-service.nix
    ./network-namespace.nix
    ./home.nix
  ];

  options.operator = {
    agents = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule agentModule);
      default = { };
      description = "Agent accounts to create on this host, keyed by name.";
    };

    claudePackage = lib.mkOption {
      type = lib.types.package;
      description = "Claude Code package the agents and their services use.";
    };

    owner = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "jdoe";
      description = ''
        Who runs this box's agents, used to name them where others see them
        (for example their devices in a shared tailnet).
      '';
    };
  };

  config =
    let
      enabled = lib.filterAttrs (_: a: a.enable) config.operator.agents;
    in
    lib.mkIf (enabled != { }) {
      assertions = lib.concatLists (
        lib.mapAttrsToList (name: agent: [
          {
            assertion = agent.publicKey != null -> agent.publicKey != "";
            message = "operator.agents.${name}.publicKey must be a real key or null.";
          }
          {
            assertion = !(agent.extraRepos ? ${agent.repo.directory}) && !(agent.extraRepos ? checkout);
            message = "operator.agents.${name}.extraRepos must not name the main checkout, ${agent.repo.directory}, or `checkout`, which names its clone's unit.";
          }
        ]) enabled
      );

      # Agent tooling runs downloaded binaries that expect a normal FHS layout.
      programs.nix-ld.enable = true;
    };
}
