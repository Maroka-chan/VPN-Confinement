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
    assertions = [
      {
        assertion = config.security.enableWrappers;
        message = "programs.vpntunnel.enable requires security.enableWrappers, as vpntunnel is installed with the other wrappers.";
      }
    ];

    # vpntunnel hides systemd-resolved's directory from the commands it runs.
    # It can only do that when the directory exists, so create it even
    # without resolved: a command started before resolved is enabled would
    # see it otherwise. The ":" prefixes leave an existing directory alone,
    # as resolved owns it while it runs.
    systemd.tmpfiles.rules = ["d /run/systemd/resolve :0755 :root :root -"];

    # suid-sgid-wrappers.service recreates the wrapper directory without
    # vpntunnel each time it runs, which can be more than once during boot.
    # Installing vpntunnel as part of that service makes every run include
    # it. In a service of its own, a run that starts while vpntunnel is being
    # installed would leave it missing: systemd merges the request to install
    # it again into the job that is already running.
    systemd.services.suid-sgid-wrappers.serviceConfig.ExecStartPost = let
      inherit (config.security) wrapperDir;
      install = pkgs.writeShellScript "install-vpntunnel" ''
        set -e
        export PATH=${lib.makeBinPath [pkgs.coreutils pkgs.libcap]}

        # Copy vpntunnel binary
        cp ${vpntunnel}/bin/vpntunnel "${wrapperDir}/vpntunnel"

        # Prevent races
        chmod 0000 "${wrapperDir}/vpntunnel"
        chown root:root "${wrapperDir}/vpntunnel"

        # Set capabilities WITHOUT cap_setpcap (no ambient conversion)
        setcap cap_sys_admin+ep "${wrapperDir}/vpntunnel"

        # Set executable permissions
        chmod 0511 "${wrapperDir}/vpntunnel"
      '';
      # "-": the other wrappers are in place already, so don't fail them
    in ["-${install}"];
  };
}
