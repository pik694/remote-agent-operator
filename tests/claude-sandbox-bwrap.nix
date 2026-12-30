# Claude Code's sandbox runs each Bash command in bubblewrap, which needs a
# /proc of its own. Under the Claude service's hardening, the kernel refuses
# that mount while systemd's ProtectKernelTunables, ProtectKernelLogs and
# ProtectHostname=yes mounts cover parts of /proc. A oneshot with the service's own serviceConfig
# runs bwrap the way the sandbox does: it works for an agent with
# claudeService.sandbox, and still fails for one without, so the test proves
# the unit settings are what decides.
{ self, home-manager }:
{ ... }:
let
  agent = uid: sandbox: {
    inherit uid;
    repo.url = "file:///srv/widget.git";
    git = {
      userName = "Jane Doe";
      userEmail = "jane+acme@example.com";
    };
    githubTokenFile = "/run/secrets/gh-${toString uid}";
    githubTokenEnvFile = "/run/secrets/${toString uid}.env";
    claudeService = {
      enable = true;
      sandbox.enable = sandbox;
    };
  };
in
{
  name = "claude-sandbox-bwrap";

  nodes.box =
    { config, lib, pkgs, ... }:
    let
      # The agent's Claude service, running bwrap instead of claude.
      bwrapUnder = user: {
        path = config.systemd.services.${user}.path;
        serviceConfig = config.systemd.services.${user}.serviceConfig // {
          Type = "oneshot";
          Restart = "no";
          ExecStart = lib.escapeShellArgs [
            "${pkgs.bubblewrap}/bin/bwrap"
            "--unshare-all"
            "--die-with-parent"
            "--ro-bind"
            "/"
            "/"
            "--dev"
            "/dev"
            "--proc"
            "/proc"
            "--tmpfs"
            "/tmp"
            "${pkgs.coreutils}/bin/test"
            "-r"
            "/proc/self/status"
          ];
        };
      };
    in
    {
      imports = [
        home-manager.nixosModules.home-manager
        self.nixosModules.agents
      ];

      operator.agents.claude-acme = agent 1001 true;
      operator.agents.claude-globex = agent 1002 false;

      systemd.tmpfiles.rules = [
        "d /run/secrets 0755 root root -"
        "f /run/secrets/1001.env 0400 claude-acme users -"
        "f /run/secrets/1002.env 0400 claude-globex users -"
        # The checkout the service starts in; nothing clones it here.
        "d /home/claude-acme/widget 0700 claude-acme users -"
        "d /home/claude-globex/widget 0700 claude-globex users -"
      ];

      systemd.services.claude-acme-bwrap = bwrapUnder "claude-acme";
      systemd.services.claude-globex-bwrap = bwrapUnder "claude-globex";
    };

  testScript = ''
    box.wait_for_unit("multi-user.target")

    with subtest("bubblewrap runs under the service of an agent with the sandbox"):
        box.succeed("systemctl start claude-acme-bwrap")
        box.succeed("systemctl show -p Result --value claude-acme-bwrap | grep -x success")

    with subtest("bubblewrap still can't mount /proc under the service of an agent without it"):
        box.fail("systemctl start claude-globex-bwrap")
        box.succeed("journalctl -u claude-globex-bwrap | grep \"Can't mount proc\"")
  '';
}
