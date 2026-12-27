# Runs the module in a systemd-nspawn container with private users. nspawn
# only exposes part of sysfs there, so the kernel refuses to mount a new one,
# which `ip netns exec` always does.
{lib, ...}: let
  # Keys generated for this test only
  serverKey = "SElCf8XWdOZO+N7JaCpQSzHYuClOmkw5dZDYRn60IVo=";
  serverPub = "cpW16HoXmK3x3XPP9iU2CKn+SffuDa8tWuq5UuKtHCM=";
  clientKey = "cON+/kS4i4mUAuo3oRzMZmV/sk43Hh8+GwyByRMC9XA=";
  clientPub = "P9GCrucbySJedI+3/7d8SdlqxJ2IqKEepx3cSp/GcmI=";
in {
  name = "VPN-Confinement nspawn";

  # The container's host, which is also the VPN provider
  nodes.machine = {pkgs, ...}: {
    # The container's /nix/store is an idmapped mount, which the default
    # virtiofs store doesn't support
    virtualisation.useNixStoreImage = true;
    virtualisation.writableStore = false;
    # Bind mounted into the container, but missing without a writable store
    systemd.tmpfiles.rules = ["d /nix/var/nix/db 0755 root root -"];

    # Modules the container can't load itself
    boot.kernelModules = ["wireguard" "veth" "bridge" "nf_tables" "nft_compat" "nft_chain_nat" "xt_conntrack" "xt_LOG" "xt_limit" "xt_MASQUERADE" "xt_nat"];

    networking.firewall.enable = false;
    networking.wireguard.interfaces.wg0 = {
      ips = ["10.100.0.1/24"];
      listenPort = 51820;
      privateKey = serverKey;
      peers = [
        {
          publicKey = clientPub;
          allowedIPs = ["10.100.0.2/32"];
        }
      ];
    };

    systemd.services.vpnweb = {
      wantedBy = ["multi-user.target"];
      script = ''
        mkdir -p /tmp/vpnweb && echo "hello via vpn" > /tmp/vpnweb/index.html
        exec ${pkgs.python3}/bin/python3 -m http.server 8080 --directory /tmp/vpnweb
      '';
    };

    containers.vpn = {
      autoStart = true;
      privateNetwork = true;
      privateUsers = "pick";
      hostAddress = "10.250.0.1";
      localAddress = "10.250.0.2";
      config = {pkgs, ...}: {
        imports = [../modules/vpn-netns.nix];
        system.stateVersion = lib.trivial.release;

        environment.etc."wireguard/wg0.conf" = {
          mode = "0600";
          text = ''
            [Interface]
            PrivateKey = ${clientKey}
            Address = 10.100.0.2/24
            DNS = 10.100.0.1

            [Peer]
            PublicKey = ${serverPub}
            AllowedIPs = 0.0.0.0/0
            Endpoint = 10.250.0.1:51820
          '';
        };

        vpnNamespaces.wg = {
          enable = true;
          wireguardConfigFile = "/etc/wireguard/wg0.conf";
        };

        systemd.services.confined = {
          wantedBy = ["multi-user.target"];
          vpnConfinement.enable = true;
          vpnConfinement.vpnNamespace = "wg";
          serviceConfig = {
            DynamicUser = true;
            ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
          };
        };

        environment.systemPackages = [pkgs.curl pkgs.iptables pkgs.wireguard-tools];
      };
    };
  };

  testScript = ''
    import shlex

    def in_container(cmd):
        cmd = f"export PATH=/run/current-system/sw/bin; {cmd}"
        return f"systemd-run --machine=vpn --wait --pipe --quiet -- /run/current-system/sw/bin/sh -c {shlex.quote(cmd)} 2>&1"

    machine.wait_for_unit("wireguard-wg0.service")
    machine.wait_for_unit("vpnweb.service")
    machine.wait_for_unit("container@vpn.service")
    machine.execute(in_container("systemctl is-system-running --wait"))
    print(machine.execute(in_container("journalctl -b --no-pager -u wg.service -u wg-tunnel.service -u confined.service"))[1])
    print(machine.execute(in_container("cat /proc/sys/net/ipv4/ping_group_range; nsenter --net=/run/netns/wg cat /proc/sys/net/ipv4/ping_group_range"))[1])

    with subtest("the namespace, tunnel and confined service start"):
        for unit in ["wg", "wg-tunnel", "confined"]:
            machine.wait_until_succeeds(in_container(f"systemctl is-active {unit}.service"), timeout=30)

    pid = machine.succeed(in_container("systemctl show -p MainPID --value confined.service")).strip()
    as_confined = f"nsenter -t {pid} -m -n"

    def check():
        machine.wait_until_succeeds(in_container(f"{as_confined} curl -sf --max-time 5 http://10.100.0.1:8080 | grep 'hello via vpn'"), timeout=30)

    with subtest("the confined service reaches the VPN through the tunnel"):
        check()
        machine.succeed(in_container(f"{as_confined} grep 'nameserver 10.100.0.1' /etc/resolv.conf"))

    with subtest("the firewall is applied inside the namespace, not the container"):
        machine.succeed(in_container("nsenter --net=/run/netns/wg iptables -S OUTPUT | grep -- '-o veth-wg.*NEW.*DROP'"))
        machine.fail(in_container("iptables -S | grep dns-leak"))

    with subtest("without the tunnel, traffic doesn't leave through the container"):
        machine.succeed(in_container("curl -sf --max-time 3 http://10.250.0.1:8080"))
        machine.succeed(in_container("systemctl stop wg-tunnel.service"))
        assert machine.succeed(in_container("nsenter --net=/run/netns/wg wg show wg0 peers")).strip() == ""
        machine.fail(in_container(f"{as_confined} curl -sf --max-time 3 http://10.250.0.1:8080"))
        machine.succeed(in_container("systemctl start wg-tunnel.service"))
        check()

    with subtest("reloading keeps the confined service running"):
        machine.succeed(in_container("systemctl reload wg.service"))
        assert machine.succeed(in_container("systemctl show -p MainPID --value confined.service")).strip() == pid
        check()

    with subtest("the namespace can be stopped and started again"):
        machine.succeed(in_container("systemctl stop wg.service"))
        machine.fail(in_container("test -e /run/netns/wg"))
        machine.succeed(in_container("systemctl start wg.service confined.service"))
  '';
}
