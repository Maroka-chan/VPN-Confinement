{
  config,
  lib,
  pkgs,
  ...
}: let
  # Built from the system's own nixpkgs, also when the module is imported
  # without the flake or with nixpkgs.pkgs set, where overlays don't apply
  vpntunnel = pkgs.callPackage ../pkgs/vpn-tunnel.nix {};
in {
  options.programs.vpntunnel.enable = lib.mkEnableOption "vpntunnel";

  config = lib.mkIf config.programs.vpntunnel.enable {
    # vpntunnel hides systemd-resolved's directory from the commands it runs.
    # It can only do that when the directory exists, so create it even
    # without resolved: a command started before resolved is enabled would
    # see it otherwise. The ":" prefixes leave an existing directory alone,
    # as resolved owns it while it runs.
    systemd.tmpfiles.rules = ["d /run/systemd/resolve :0755 :root :root -"];

    systemd.services.vpntunnel-wrapper = let
      wrapperDir = config.security.wrapperDir;
    in {
      description = "Install vpntunnel with capabilities";

      # suid-sgid-wrappers.service recreates the wrapper directory without
      # vpntunnel each time it runs, which can be more than once during
      # boot. Being wanted by it reinstalls vpntunnel after every run.
      wantedBy = ["sysinit.target" "suid-sgid-wrappers.service"];
      partOf = ["suid-sgid-wrappers.service"];
      after = ["suid-sgid-wrappers.service"];
      before = ["sysinit.target" "shutdown.target"];
      conflicts = ["shutdown.target"];

      unitConfig = {
        DefaultDependencies = false;
        RequiresMountsFor = [
          "/nix/store"
          "/run/wrappers"
        ];
      };

      serviceConfig.Type = "oneshot";

      script = ''
        # Ensure wrapper directory exists (created by suid-sgid-wrappers)
        if [ ! -d "${wrapperDir}" ]; then
          echo "Error: ${wrapperDir} does not exist"
          exit 1
        fi

        # Remove old version if exists (for updates)
        rm -f "${wrapperDir}/vpntunnel"

        # Copy vpntunnel binary
        cp ${vpntunnel}/bin/vpntunnel "${wrapperDir}/vpntunnel"

        # Prevent races
        chmod 0000 "${wrapperDir}/vpntunnel"
        chown root:root "${wrapperDir}/vpntunnel"

        # Set capabilities WITHOUT cap_setpcap (no ambient conversion)
        ${pkgs.libcap}/bin/setcap cap_sys_admin+ep "${wrapperDir}/vpntunnel"

        # Set executable permissions
        chmod 0511 "${wrapperDir}/vpntunnel"
      '';
    };
  };
}
