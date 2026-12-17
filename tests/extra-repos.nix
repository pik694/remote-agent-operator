# An agent's extraRepos are cloned with its main repository's keys and each gets
# a Remote Control service of its own, in its own checkout and dev shell, with
# the same sandbox and namespace as the main one; the main service is unchanged.
# Evaluated only, so it fails at evaluation time.
{
  self,
  home-manager,
  nixpkgs,
}:
let
  inherit (nixpkgs) lib;

  system =
    extraRepos:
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
            inherit extraRepos;
            git = {
              userName = "Jane Doe";
              userEmail = "jane+acme@example.com";
            };
            githubTokenFile = "/run/secrets/gh-acme";
            githubTokenEnvFile = "/run/secrets/claude-acme.env";
            network.namespace.enable = true;
            claudeService = {
              enable = true;
              devShell = "agent";
            };
          };
        }
      ];
    }).config;

  plain = system { };
  withGadget = system {
    gadget = {
      url = "git@github.com:acme/gadget.git";
      devShell = "default";
    };
  };
  services = withGadget.systemd.services;
  main = services.claude-acme;
  gadget = services.claude-acme-gadget;
  clone = services.claude-acme-checkout-gadget;
in
assert lib.assertMsg (
  main.serviceConfig.ExecStart == plain.systemd.services.claude-acme.serviceConfig.ExecStart
  && main.serviceConfig.WorkingDirectory == "/home/claude-acme/widget"
) "the main repository's service must not change when an agent gains extraRepos";
assert lib.assertMsg
  (
    lib.hasInfix "url=git@github.com:acme/gadget.git\n" clone.script
    && lib.hasInfix "repo=/home/claude-acme/gadget\n" clone.script
    && lib.hasInfix "-i /home/claude-acme/.ssh/widget-gh-auth" clone.script
  )
  "an extra repository must be cloned into its own directory with the main repository's key, got: ${clone.script}";
assert lib.assertMsg
  (
    gadget.serviceConfig.WorkingDirectory == "/home/claude-acme/gadget"
    &&
      gadget.requires == [
        "claude-acme-checkout-gadget.service"
        "claude-acme-netns.service"
        "nscd.service"
      ]
    && lib.elem "/home/claude-acme/gadget" gadget.unitConfig.ConditionPathExists
  )
  "an extra repository's service must run in its own checkout, after its clone, in the agent's namespace";
assert lib.assertMsg
  (
    lib.hasInfix "/home/claude-acme/gadget#default" gadget.serviceConfig.ExecStart.text
    && lib.hasInfix "/.claude/projects/-home-claude-acme-gadget/bridge-pointer.json" gadget.serviceConfig.ExecStart.text
    && lib.hasInfix "/bin/claude remote-control --spawn worktree" gadget.serviceConfig.ExecStart.text
  )
  "an extra repository's Remote Control must start in its own dev shell and keep its own environment pointer, got: ${gadget.serviceConfig.ExecStart.text}";
assert lib.assertMsg
  (
    removeAttrs gadget.serviceConfig [
      "ExecStart"
      "WorkingDirectory"
    ] == removeAttrs main.serviceConfig [
      "ExecStart"
      "WorkingDirectory"
    ]
  )
  "an extra repository's service must share the main service's sandbox, account, network and memory limits";
nixpkgs.legacyPackages.x86_64-linux.emptyFile
