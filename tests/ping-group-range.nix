# net.ipv4.ping_group_range is per network namespace, and a new namespace
# starts with "1 0": no group may open unprivileged ICMP sockets. The setup
# script sets it in the VPN namespace, which:
#
# - lets confined services ping without CAP_NET_RAW (host node)
# - must not fail the namespace setup in an unprivileged container, where only
#   the GIDs mapped into the container may be written (container node)
{lib, ...}: let
  # Keys generated for this test only. The peer is never reached: setting up
  # the namespace doesn't wait on the network.
  clientKey = "cON+/kS4i4mUAuo3oRzMZmV/sk43Hh8+GwyByRMC9XA=";
  serverPub = "cpW16HoXmK3x3XPP9iU2CKn+SffuDa8tWuq5UuKtHCM=";

  vpnConfig = {pkgs, ...}: {
    imports = [../modules/vpn-netns.nix];

    environment.etc."wireguard/wg0.conf" = {
      mode = lib.mkDefault "0600";
      text = ''
        [Interface]
        PrivateKey = ${clientKey}
        Address = 10.100.0.2/24
        DNS = 10.100.0.1

        [Peer]
        PublicKey = ${serverPub}
        AllowedIPs = 0.0.0.0/0
        Endpoint = 192.0.2.1:51820
      '';
    };

    vpnNamespaces.wg = {
      enable = true;
      wireguardConfigFile = "/etc/wireguard/wg0.conf";
    };

    # A hardened, unprivileged confined service pinging with the plain
    # iputils binary, not the NixOS wrapper, so it has no CAP_NET_RAW and
    # needs an unprivileged ICMP socket.
    systemd.services.pinger = {
      wantedBy = ["multi-user.target"];
      vpnConfinement.enable = true;
      vpnConfinement.vpnNamespace = "wg";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        DynamicUser = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ExecStart = "${pkgs.iputils}/bin/ping -c 1 -W 3 127.0.0.1";
      };
    };
  };
in {
  name = "VPN-Confinement ping_group_range";

  nodes = {
    host = {
      imports = [vpnConfig];
    };

    # Runs the setup script like an unprivileged LXC container would: as root
    # of a user namespace that only maps 65536 UIDs and GIDs, with its own
    # network and mount namespaces.
    #
    # A systemd-nspawn container with private users can't be used: it gives
    # the container no fully visible sysfs, so `ip netns exec` can't mount
    # one ("Mount too revealing") and the script fails before the sysctl.
    container = {pkgs, ...}: {
      imports = [vpnConfig];
      # Started by hand inside the user namespace
      systemd.services.wg.wantedBy = lib.mkForce [];
      systemd.services.pinger.wantedBy = lib.mkForce [];
      # Owned by a UID that isn't mapped into the user namespace
      environment.etc."wireguard/wg0.conf".mode = "0644";
      environment.systemPackages = [pkgs.util-linux];
      # Modules the user namespace can't load itself
      boot.kernelModules = ["wireguard" "veth" "bridge" "nf_tables" "nft_compat" "nft_chain_nat" "xt_conntrack" "xt_LOG" "xt_limit" "xt_MASQUERADE" "xt_nat"];
    };
  };

  testScript = {nodes, ...}: let
    up = nodes.container.systemd.services.wg.serviceConfig.ExecStart;
  in ''
    start_all()

    with subtest("host: setting up the namespace succeeds"):
        host.wait_for_unit("wg.service")

    with subtest("host: the namespace allows unprivileged ICMP sockets like the host"):
        host_range = host.succeed("cat /proc/sys/net/ipv4/ping_group_range").split()
        netns_range = host.succeed("ip netns exec wg cat /proc/sys/net/ipv4/ping_group_range").split()
        print(f"host: {host_range}, netns: {netns_range}")
        assert netns_range == host_range, netns_range

    with subtest("host: an unprivileged confined service can ping"):
        host.wait_for_unit("pinger.service")

    with subtest("host: without the sysctl, the confined service can't ping"):
        host.succeed("ip netns exec wg sysctl -w net.ipv4.ping_group_range='1 0'")
        host.fail("systemctl restart pinger.service")

    container.wait_for_unit("multi-user.target")
    container.succeed("mkdir -p /etc/netns /run/netns")

    # Runs a command as root of the "container"
    def in_container(cmd):
        setup = "mount -t tmpfs tmpfs /run/netns && mount -t tmpfs tmpfs /etc/netns && ip link set lo up"
        return (
            "unshare --user --map-users=0:100000:65536 --map-groups=0:100000:65536 --setuid 0 --setgid 0"
            f" --net --mount --propagation private --fork -- sh -c {f'{setup} && {cmd}'!r}"
        )

    with subtest("container: only 65536 GIDs are mapped"):
        out = container.succeed(in_container("cat /proc/self/gid_map"))
        print(out)
        assert out.split() == ["0", "100000", "65536"], out

    with subtest("container: the full GID range can't be written"):
        out = container.fail(in_container("sysctl -w net.ipv4.ping_group_range='0 2147483647'") + " 2>&1")
        assert "Invalid argument" in out, out

    with subtest("container: setting up the namespace succeeds"):
        status, out = container.execute(in_container("${up} && ip netns exec wg cat /proc/sys/net/ipv4/ping_group_range") + " 2>&1")
        print(out)
        assert status == 0, f"wg-up failed with {status}"
  '';
}
