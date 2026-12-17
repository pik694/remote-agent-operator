{ config, pkgs, lib, ... }:
let
  agents = lib.filterAttrs (_: a: a.enable && a.claudeService.enable) config.operator.agents;

  # One `claude remote-control` in `directory`, after the unit that clones it.
  claudeService =
    agent:
    {
      directory,
      devShell,
      checkoutUnit,
      unitName,
    }:
    let
      paths = import ./paths.nix agent;
      checkout = paths.checkout directory;
      namespaceUnits = lib.optionals agent.network.namespace.enable [
        "${agent.user}-netns.service"
        # Its /run/nscd mask needs the directory to exist (see network-namespace.nix).
        "nscd.service"
      ];
      # Only ordered after, not bound to: the service keeps running through a
      # restart of the agent's tailscaled.
      tailscaleUnits = lib.optional agent.network.namespace.tailscale.enable "${agent.user}-tailscaled.service";
      # `claude remote-control` records its environment ID in this pointer and
      # asks to reuse it on the next start, so open sessions reconnect. But
      # after 10 minutes without reaching Anthropic it gives up, deletes the
      # pointer and exits, and the restart registers a new environment that the
      # open sessions can't reach. Keep a copy while it runs and put it back
      # before a start that finds the pointer missing. While offline, every
      # start fails within seconds, so the copy has to survive many restarts.
      # If the server refuses the old ID, Claude Code deletes the pointer and
      # runs without one; a pointer missing for two checks in a row means that,
      # so the copy is dropped then.
      startScript = pkgs.writeShellScript "${unitName}-start" ''
        set -u
        pointer=${checkout.bridgePointer}
        copy=$pointer.keep
        if ! test -s "$pointer" && test -s "$copy"; then
          cp "$copy" "$pointer"
          # Claude Code ignores a pointer whose mtime is older than 4 hours.
          touch "$pointer"
        fi
        missing=0
        while sleep 60; do
          if ${pkgs.jq}/bin/jq -e '.environmentId' "$pointer" > /dev/null 2>&1; then
            missing=0
            cp "$pointer" "$copy.tmp" && mv "$copy.tmp" "$copy"
          else
            missing=$((missing + 1))
            if test "$missing" -ge 2; then
              rm -f "$copy"
            fi
          fi
        done &
        exec ${devShellPrefix}${config.operator.claudePackage}/bin/claude remote-control --spawn worktree --capacity ${toString agent.claudeService.capacity}${settingsFlag}${permissionModeFlag}
      '';
      sandbox = agent.claudeService.sandbox;
      # Under the home, as `~/...`: the form Claude Code's sandbox paths take.
      inHome = path: "~/" + lib.removePrefix "${paths.home}/" path;
      # The sessions' Bash commands run in Claude Code's sandbox (bubblewrap).
      # A file in the store, so no session can change its own sandbox.
      settingsFile = pkgs.writeText "${agent.user}-claude-settings.json" (
        builtins.toJSON {
          sandbox = lib.recursiveUpdate {
            enabled = true;
            network = {
              # The Docker socket under the home and the Nix daemon's. On
              # Linux, Claude Code can't allow single socket paths.
              allowAllUnixSockets = true;
              # Git over SSH, and gh.
              allowedDomains = [
                "github.com"
                "api.github.com"
              ];
            };
            filesystem = {
              # The sandbox hides ~/.ssh but for public keys; git needs its
              # config and keys to fetch, push and sign commits.
              allowRead = [
                "~/.ssh/config"
                (inHome paths.authKey)
                (inHome paths.signingKey)
              ];
              # TMPDIR, which Docker bind-mounts test files from.
              allowWrite = [ (inHome paths.tmpDir) ];
            };
          } sandbox.settings;
        }
      );
      settingsFlag = lib.optionalString sandbox.enable " --settings ${settingsFile}";
      permissionModeFlag = lib.optionalString (agent.claudeService.permissionMode != null) (
        " --permission-mode ${agent.claudeService.permissionMode}"
      );
      devShellPrefix = lib.optionalString (devShell != null) (
        lib.escapeShellArgs [
          "${config.nix.package}/bin/nix"
          "develop"
          "${checkout.repoPath}#${devShell}"
          "--command"
        ]
        + " "
      );
    in
    {
      description = "Claude Code Remote Control for ${agent.user} (${directory})";
      wantedBy = [ "multi-user.target" ];
      requires = [ checkoutUnit ] ++ namespaceUnits;
      wants = tailscaleUnits;
      after = [ checkoutUnit ] ++ namespaceUnits ++ tailscaleUnits;
      # Skipped rather than failing until the checkout exists and the agent has
      # signed in to Claude, so deploys before then don't roll back; the
      # sign-in steps end with a restart that starts it.
      unitConfig.ConditionPathExists = [
        checkout.repoPath
        paths.claudeCredentials
      ];
      path = lib.optionals sandbox.enable [
        pkgs.bubblewrap
        pkgs.socat
        pkgs.ripgrep
      ]
      ++ [
        "/run/wrappers"
        "/run/current-system/sw"
        "/etc/profiles/per-user/${agent.user}"
      ];
      serviceConfig = {
        Type = "simple";
        User = agent.user;
        WorkingDirectory = checkout.repoPath;
        EnvironmentFile = agent.githubTokenEnvFile;
        Environment =
          [
            # PrivateTmp's /tmp is invisible to the Docker daemon, so files
            # that tests bind-mount into containers must live under the home.
            "TMPDIR=${paths.tmpDir}"
          ]
          ++ lib.optionals agent.docker.enable [
            "DOCKER_HOST=unix://${paths.dockerSocket}"
            "TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE=${paths.dockerSocket}"
          ];
        ExecStart = startScript;
        Restart = "always";
        RestartSec = 30;

        # Sandbox: agents see and write only their own home; the rest is
        # read-only and other homes are hidden. Not restricted, because agent
        # tooling needs them: W^X memory (Node's JIT) and the network.
        # With claudeService.sandbox, ProtectKernelTunables and
        # ProtectKernelLogs are off and ProtectHostname is "private": they
        # mount over parts of /proc, and the kernel then refuses bubblewrap a
        # /proc of its own ("Mount too revealing"). Their paths are
        # root's to write anyway, and syslog() stays denied below; see
        # "Security model" in README.md.
        UMask = "0077";
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectSystem = "strict";
        ProtectHome = "tmpfs";
        BindPaths = [ paths.home ];
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectProc = "invisible";
        ProtectKernelTunables = !sandbox.enable;
        ProtectKernelModules = true;
        ProtectKernelLogs = !sandbox.enable;
        ProtectControlGroups = true;
        ProtectClock = true;
        # Its own UTS namespace either way; "private" doesn't also mount the
        # hostname files in /proc read-only, which bubblewrap can't live with.
        ProtectHostname = if sandbox.enable then "private" else true;
        RestrictSUIDSGID = true;
        RestrictRealtime = true;
        LockPersonality = true;
        KeyringMode = "private";
        RemoveIPC = true;
        SystemCallArchitectures = "native";
        # Deny syscall groups agents never need, and the kernel log
        # (syslog, as ProtectKernelLogs would). @mount (bubblewrap) and @debug
        # (strace, debuggers) stay allowed.
        SystemCallFilter = [ "~@clock @cpu-emulation @module @obsolete @raw-io @reboot @swap syslog" ];
        SystemCallErrorNumber = "EPERM";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
          "AF_NETLINK"
        ];

        MemoryHigh = agent.claudeService.memoryHigh;
        MemoryMax = agent.claudeService.memoryMax;
        TasksMax = 4096;
      }
      // lib.optionalAttrs agent.network.namespace.enable (
        import ./namespace-view.nix { inherit lib; } agent
      );
    };
in
{
  config = lib.mkIf (agents != { }) {
    systemd.services = lib.mkMerge (
      lib.mapAttrsToList (
        _: agent:
        {
          ${agent.user} = claudeService agent {
            inherit (agent.repo) directory;
            inherit (agent.claudeService) devShell;
            checkoutUnit = "${agent.user}-checkout.service";
            unitName = agent.user;
          };
        }
        // lib.mapAttrs' (
          directory: repo:
          lib.nameValuePair "${agent.user}-${directory}" (
            claudeService agent {
              inherit directory;
              inherit (repo) devShell;
              checkoutUnit = "${agent.user}-checkout-${directory}.service";
              unitName = "${agent.user}-${directory}";
            }
          )
        ) agent.extraRepos
      ) agents
    );
  };
}
