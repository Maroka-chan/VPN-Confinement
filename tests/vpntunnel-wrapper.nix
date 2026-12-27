# suid-sgid-wrappers.service recreates the wrapper directory without
# vpntunnel each time it runs, so vpntunnel must be installed again after
# every run, also when runs follow each other closely, as they can at boot.
{
  lib,
  pkgs,
  ...
}: {
  name = "VPN-Confinement vpntunnel wrapper";

  nodes.machine = {
    imports = [../modules/vpn-netns.nix];
    programs.vpntunnel.enable = lib.mkDefault true;
    specialisation.without.configuration.programs.vpntunnel.enable = false;
  };

  testScript = {nodes, ...}: let
    system = nodes.machine.system.build.toplevel;
  in ''
    vpntunnel = "/run/wrappers/bin/vpntunnel"

    machine.wait_for_unit("multi-user.target")

    with subtest("vpntunnel is installed with its capability at boot"):
        machine.wait_until_succeeds(f"${pkgs.libcap}/bin/getcap {vpntunnel} | grep cap_sys_admin=ep", timeout=30)

    with subtest("vpntunnel is still there after the wrappers are recreated twice in a row"):
        missing = 0
        for _ in range(10):
            # The second run starts right as the first one finishes
            machine.succeed(
                "systemctl start suid-sgid-wrappers.service;"
                "systemctl start suid-sgid-wrappers.service;"
                "sleep 1; systemctl reset-failed")
            missing += machine.execute(f"test -x {vpntunnel}")[0] != 0
        print(f"missing after {missing} of 10 rounds")
        assert missing == 0, f"missing after {missing} of 10 rounds"

    with subtest("switching configurations removes and installs vpntunnel"):
        machine.succeed("${system}/specialisation/without/bin/switch-to-configuration test")
        machine.fail(f"test -e {vpntunnel}")
        machine.succeed("${system}/bin/switch-to-configuration test")
        machine.wait_until_succeeds(f"test -x {vpntunnel}", timeout=30)
        # The other wrappers are intact
        machine.succeed("test -u /run/wrappers/bin/mount")
  '';
}
