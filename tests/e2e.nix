# Confines a service in a namespace connected to a real WireGuard server, and
# checks that its traffic goes through the tunnel, also after a reload.
{lib, ...}: let
  # Keys generated for this test only
  serverKey = "SElCf8XWdOZO+N7JaCpQSzHYuClOmkw5dZDYRn60IVo=";
  serverPub = "cpW16HoXmK3x3XPP9iU2CKn+SffuDa8tWuq5UuKtHCM=";
  clientKey = "cON+/kS4i4mUAuo3oRzMZmV/sk43Hh8+GwyByRMC9XA=";
  clientPub = "P9GCrucbySJedI+3/7d8SdlqxJ2IqKEepx3cSp/GcmI=";
in {
  name = "VPN-Confinement end to end";

  nodes = {
    # The VPN provider: a WireGuard server with a web server and a DNS
    # server behind it. Also acts as a machine on the LAN.
    #
    # The DNS server also answers on 10.100.0.53, which isn't in the
    # WireGuard config, so confined services must not be able to use it.
    vpnserver = {pkgs, ...}: {
      networking.wireguard.interfaces.wg0 = {
        ips = ["10.100.0.1/24" "10.100.0.53/32"];
        listenPort = 51820;
        privateKey = serverKey;
        peers = [
          {
            publicKey = clientPub;
            allowedIPs = ["10.100.0.2/32"];
          }
        ];
      };
      networking.firewall = {
        allowedUDPPorts = [51820];
        interfaces.wg0.allowedTCPPorts = [8080 53];
        interfaces.wg0.allowedUDPPorts = [53];
      };

      systemd.services.vpnweb = {
        wantedBy = ["multi-user.target"];
        script = ''
          mkdir -p /tmp/vpnweb && echo "hello via vpn" > /tmp/vpnweb/index.html
          exec ${pkgs.python3}/bin/python3 -m http.server 8080 --bind 0.0.0.0 --directory /tmp/vpnweb
        '';
      };

      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          listen-address = ["10.100.0.1" "10.100.0.53"];
          bind-dynamic = true;
          no-resolv = true;
          address = "/test.vpn/10.100.0.1";
        };
      };

      environment.systemPackages = [pkgs.curl pkgs.wireguard-tools];
    };

    host = {
      pkgs,
      nodes,
      ...
    }: {
      imports = [../modules/vpn-netns.nix];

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
          Endpoint = ${nodes.vpnserver.networking.primaryIPAddress}:51820
        '';
      };

      vpnNamespaces.wg = {
        enable = true;
        wireguardConfigFile = "/etc/wireguard/wg0.conf";
        allowedIngress = ["192.168.1.0/24"];
        portMappings = [9091];
        vpn.allowedTCPPorts = [7000];
      };

      systemd.services.confined = {
        wantedBy = ["multi-user.target"];
        vpnConfinement.enable = true;
        vpnConfinement.vpnNamespace = "wg";
        script = ''
          mkdir -p /tmp/confined && echo "hello from the namespace" > /tmp/confined/index.html
          ${pkgs.python3}/bin/python3 -m http.server 9091 --directory /tmp/confined &
          ${pkgs.python3}/bin/python3 -m http.server 7000 --directory /tmp/confined &
          wait
        '';
      };

      environment.systemPackages = [pkgs.curl pkgs.dig pkgs.wireguard-tools pkgs.iptables];

      # vpntunnel, for running commands in the namespace as a normal user
      programs.vpntunnel.enable = true;
      users.users.alice.isNormalUser = true;

      # Not the default, to check that the namespace gets the host's setting
      boot.kernel.sysctl."net.ipv4.ping_group_range" = "0 100000";
    };
  };

  testScript = {nodes, ...}: let
    hostIP = nodes.host.networking.primaryIPAddress;
    serverIP = nodes.vpnserver.networking.primaryIPAddress;
  in ''
    start_all()
    vpnserver.wait_for_unit("wireguard-wg0.service")
    vpnserver.wait_for_unit("vpnweb.service")
    vpnserver.wait_for_unit("dnsmasq.service")
    host.wait_for_unit("confined.service")
    host.wait_until_succeeds('[ "$(systemctl show -p SubState --value wg-tunnel.service)" = exited ]', timeout=90)

    pid = host.succeed("systemctl show -p MainPID --value confined.service").strip()
    as_confined = f"nsenter -t {pid} -m -n"

    with subtest("a confined service reaches the VPN's network through the tunnel"):
        host.wait_until_succeeds(f"{as_confined} curl -sf --max-time 5 http://10.100.0.1:8080 | grep 'hello via vpn'", timeout=60)
        handshake = host.succeed("ip netns exec wg wg show wg0 latest-handshakes")
        assert handshake.split()[1] != "0", handshake

    with subtest("a confined service resolves names through the VPN's DNS"):
        out = host.succeed(f"{as_confined} getent hosts test.vpn")
        assert "10.100.0.1" in out, out

    with subtest("a confined service only reaches the configured DNS server, over UDP and TCP"):
        for proto in ["+notcp", "+tcp"]:
            out = host.succeed(f"{as_confined} dig {proto} +short +time=3 +tries=1 @10.100.0.1 test.vpn")
            assert out.strip() == "10.100.0.1", out
        # The same DNS server, on an address that isn't in the WireGuard config
        for proto in ["+notcp", "+tcp"]:
            host.fail(f"{as_confined} dig {proto} +short +time=3 +tries=1 @10.100.0.53 test.vpn")

    with subtest("the VPN reaches an allowed port of the confined service"):
        vpnserver.succeed("curl -sf --max-time 5 http://10.100.0.2:7000 | grep 'hello from the namespace'")

    with subtest("the LAN reaches the confined service through a port mapping"):
        vpnserver.succeed("curl -sf --max-time 5 http://${hostIP}:9091 | grep 'hello from the namespace'")

    with subtest("the confined service can't reach the LAN outside the tunnel"):
        host.fail(f"{as_confined} curl -sf --max-time 3 http://${serverIP}:8080")

    with subtest("a normal user runs commands through the VPN with vpntunnel"):
        # Installed by a oneshot service at boot
        host.wait_until_succeeds("test -x /run/wrappers/bin/vpntunnel", timeout=60)
        as_alice = "su alice -c '/run/wrappers/bin/vpntunnel wg {}'"
        host.succeed(as_alice.format("curl -sf --max-time 5 http://10.100.0.1:8080") + " | grep 'hello via vpn'")
        out = host.succeed(as_alice.format("getent hosts test.vpn"))
        assert "10.100.0.1" in out, out
        # Unprivileged ping, allowed by the namespace's ping_group_range,
        # which is copied from the host
        ping_range = host.succeed("ip netns exec wg cat /proc/sys/net/ipv4/ping_group_range")
        assert ping_range.split() == ["0", "100000"], ping_range
        host.succeed(as_alice.format("ping -c 1 -W 3 10.100.0.1"))
        # The command runs without vpntunnel's capabilities
        caps = host.succeed(as_alice.format("grep CapEff /proc/self/status"))
        assert caps.split()[1] == "0000000000000000", caps
        host.fail(as_alice.format("curl -sf --max-time 3 http://${serverIP}:8080"))

    with subtest("vpntunnel is reinstalled when the wrappers are recreated"):
        # suid-sgid-wrappers.service can run more than once during boot, and
        # recreates the wrapper directory each time
        host.succeed("systemctl start suid-sgid-wrappers.service")
        host.wait_until_succeeds("test -x /run/wrappers/bin/vpntunnel", timeout=30)
        host.succeed(as_alice.format("curl -sf --max-time 5 http://10.100.0.1:8080") + " | grep 'hello via vpn'")

    with subtest("vpntunnel refuses to run without resolved's directory to hide"):
        host.succeed("rmdir /run/systemd/resolve")
        out = host.fail(as_alice.format("true") + " 2>&1")
        assert "can't be hidden" in out, out
        # The module creates it again
        host.succeed("systemd-tmpfiles --create")
        host.succeed(as_alice.format("true"))

    def still_works():
        host.wait_until_succeeds(f"{as_confined} curl -sf --max-time 5 http://10.100.0.1:8080 | grep 'hello via vpn'", timeout=60)
        out = host.succeed(f"{as_confined} getent hosts test.vpn")
        assert "10.100.0.1" in out, out
        vpnserver.succeed("curl -sf --max-time 5 http://10.100.0.2:7000 | grep 'hello from the namespace'")
        vpnserver.succeed("curl -sf --max-time 5 http://${hostIP}:9091 | grep 'hello from the namespace'")

    with subtest("everything still works after a reload, without restarting the confined service"):
        host.succeed("systemctl reload wg.service")
        assert host.succeed("systemctl show -p MainPID --value confined.service").strip() == pid
        still_works()

    with subtest("everything still works after restarting the tunnel"):
        host.succeed("systemctl restart wg-tunnel.service")
        host.wait_until_succeeds('[ "$(systemctl show -p SubState --value wg-tunnel.service)" = exited ]', timeout=90)
        assert host.succeed("systemctl show -p MainPID --value confined.service").strip() == pid
        still_works()
  '';
}
