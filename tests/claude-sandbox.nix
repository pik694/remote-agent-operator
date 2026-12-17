# An agent's Remote Control sessions run their Bash commands in Claude Code's
# sandbox unless claudeService.sandbox.enable is off: the service passes
# claude remote-control a settings file that turns it on, puts bubblewrap and
# socat on its PATH, and relaxes the /proc protections bubblewrap can't
# mount /proc under. Turned off, none of that is there. The flag and the unit
# are checked at evaluation time; the settings file is built and read.
{
  self,
  home-manager,
  nixpkgs,
}:
let
  inherit (nixpkgs) lib;
  pkgs = nixpkgs.legacyPackages.x86_64-linux;

  services =
    sandbox:
    (lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        home-manager.nixosModules.home-manager
        self.nixosModules.agents
        {
          boot.isContainer = true;
          system.stateVersion = "26.05";
          operator.agents.claude-acme = {
            uid = 1001;
            repo.url = "git@github.com:acme/widget.git";
            git = {
              userName = "Jane Doe";
              userEmail = "jane+acme@example.com";
            };
            githubTokenFile = "/run/secrets/gh-acme";
            githubTokenEnvFile = "/run/secrets/claude-acme.env";
            extraRepos.gadget.url = "git@github.com:acme/gadget.git";
            claudeService = {
              enable = true;
              inherit sandbox;
            };
          };
        }
      ];
    }).config.systemd.services;
  service = sandbox: (services sandbox).claude-acme;

  sandboxed = service {
    settings.network.allowedDomains = [ "registry.npmjs.org" ];
    settings.failIfUnavailable = true;
  };
  unsandboxed = service { enable = false; };

  start = s: s.serviceConfig.ExecStart.text;
  # An extra repository's Remote Control.
  gadget = (services { }).claude-acme-gadget;
in
assert lib.assertMsg (lib.hasInfix "/bin/claude remote-control --spawn worktree --capacity 4 --settings /nix/store/" (start sandboxed))
  "the service must pass claude remote-control its sandbox settings, got: ${start sandboxed}";
assert lib.assertMsg (lib.hasInfix " --settings /nix/store/" (start gadget) && !gadget.serviceConfig.ProtectKernelTunables)
  "an extra repository's service must be sandboxed like the main one, got: ${start gadget}";
assert lib.assertMsg (
  !lib.hasInfix "--settings" (start unsandboxed)
) "without the sandbox, claude remote-control must get no --settings, got: ${start unsandboxed}";
assert lib.assertMsg (
  !sandboxed.serviceConfig.ProtectKernelTunables && !sandboxed.serviceConfig.ProtectKernelLogs
) "with the sandbox, the unit must drop ProtectKernelTunables and ProtectKernelLogs, or bubblewrap can't mount /proc";
assert lib.assertMsg (
  sandboxed.serviceConfig.ProtectHostname == "private"
  && sandboxed.serviceConfig.ProtectProc == "invisible"
  && sandboxed.serviceConfig.PrivateDevices
  && sandboxed.serviceConfig.NoNewPrivileges
  && sandboxed.serviceConfig.CapabilityBoundingSet == ""
) "the sandbox must keep the unit's other hardening";
assert lib.assertMsg (
  unsandboxed.serviceConfig.ProtectKernelTunables
  && unsandboxed.serviceConfig.ProtectKernelLogs
  && unsandboxed.serviceConfig.ProtectHostname == true
) "without the sandbox, the unit must keep ProtectKernelTunables, ProtectKernelLogs and ProtectHostname";
assert lib.assertMsg (
  lib.any (p: lib.hasInfix "bubblewrap" "${p}") sandboxed.path
  && lib.any (p: lib.hasInfix "socat" "${p}") sandboxed.path
) "with the sandbox, bubblewrap and socat must be on the service's PATH";
assert lib.assertMsg (
  !lib.any (p: lib.hasInfix "bubblewrap" "${p}") unsandboxed.path
) "without the sandbox, the service needs no bubblewrap";
pkgs.runCommand "claude-sandbox" { nativeBuildInputs = [ pkgs.jq ]; } ''
  settings=$(grep -o -- '--settings [^ ]*' ${sandboxed.serviceConfig.ExecStart} | cut -d' ' -f2)
  jq . "$settings"
  check() {
    jq -e "$1" "$settings" > /dev/null || { echo "settings fail: $1" >&2; exit 1; }
  }
  check '.sandbox.enabled == true'
  check '.sandbox.network.allowAllUnixSockets == true'
  # The agent's own settings are merged over the module's, a list replacing
  # the module's list.
  check '.sandbox.failIfUnavailable == true'
  check '.sandbox.network.allowedDomains == ["registry.npmjs.org"]'
  check '.sandbox.filesystem.allowRead == ["~/.ssh/config", "~/.ssh/widget-gh-auth", "~/.ssh/widget-gh-signing"]'
  check '.sandbox.filesystem.allowWrite == ["~/.tmp"]'
  touch $out
''
