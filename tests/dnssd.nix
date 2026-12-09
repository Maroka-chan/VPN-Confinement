{
  config,
  lib,
  ...
}: let
  # Whether a host announcing a service warns that resolved's MulticastDNS
  # keeps it from being announced. Only evaluates the host, without a VM.
  # null leaves MulticastDNS unset.
  warnsAboutMulticastDNS = multicastDNS: let
    host = import "${config.hostPkgs.path}/nixos/lib/eval-config.nix" {
      inherit (config.hostPkgs.stdenv.hostPlatform) system;
      modules = [
        ../modules/vpn-netns.nix
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/null";
            fsType = "ext4";
          };
          system.stateVersion = "24.05";

          services.resolved = {
            enable = true;
            settings.Resolve = lib.optionalAttrs (multicastDNS != null) {
              MulticastDNS = multicastDNS;
            };
          };

          vpnNamespaces.wg = {
            enable = true;
            wireguardConfigFile = "/etc/wireguard/wg0.conf";
            portMappings = [3000];
            dnssd = [
              {
                name = "Web";
                type = "_testweb._tcp";
                port = 3000;
              }
            ];
          };
        }
      ];
    };
  in
    lib.any (lib.hasInfix "resolved's MulticastDNS is set") host.config.warnings;

  # Runs a web server inside the VPN namespace and announces it over mDNS
  server = extra: {
    pkgs,
    lib,
    ...
  }: {
    imports = [(import ../modules/vpn-netns.nix) extra];

    environment.etc."wireguard/wg0.conf".text = ''
      [Interface]
      PrivateKey = 8PZQ8felOfsPGDaAPdHaJlkf0hcCn6JGhU1DJq5Ts3M=
      Address = 10.100.0.2/24
      DNS = 1.1.1.1

      [Peer]
      PublicKey = ObYLOQ9jBDhE2a/Jxgzg3f+Navp0rXjkctKCelb0xEI=
      AllowedIPs = 0.0.0.0/0
      Endpoint = 127.0.0.1:51820
    '';
    environment.etc."web/index.html".text = "hello from the namespace";

    services.resolved.enable = true;

    vpnNamespaces.wg = {
      enable = true;
      wireguardConfigFile = "/etc/wireguard/wg0.conf";
      # The test driver puts every machine on 192.168.1.0/24
      allowedIngress = ["192.168.1.0/24"];
      portMappings = [3000];
      dnssd = [
        {
          name = "Web on %H";
          type = "_testweb._tcp";
          port = 3000;
          txt = ["path=/"];
        }
      ];
    };

    systemd.services.web = {
      wantedBy = ["multi-user.target"];
      vpnConfinement = {
        enable = true;
        vpnNamespace = "wg";
      };
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 3000 --directory /etc/web";
    };
  };
in {
  name = "VPN-Confinement DNS-SD";

  nodes = {
    # Scripted networking: nothing sets mDNS per link, so resolved uses its
    # global setting there
    server = server {};

    # NetworkManager leaves resolved's mDNS setting alone on connections that
    # don't set connection.mdns, so they follow resolved's global setting
    servernm = server ({
      config,
      lib,
      ...
    }: {
      # Let NetworkManager manage the test network's interface from boot,
      # instead of the test driver's scripted address configuration
      systemd.services."network-addresses-eth1".enable = lib.mkForce false;

      networking.networkmanager = {
        enable = true;
        ensureProfiles.profiles.lan = {
          connection = {
            id = "lan";
            type = "ethernet";
            interface-name = "eth1";
          };
          ipv4 = {
            method = "manual";
            address1 = "${config.networking.primaryIPAddress}/24";
          };
          ipv6.method = "disabled";
        };
      };
    });

    # systemd-networkd sets mDNS per link from the network's MulticastDNS,
    # which defaults to off. The LAN network enables it, as the README
    # describes.
    servernd = server {
      networking.useNetworkd = true;
      # The network networkd generates for the test network's interface
      systemd.network.networks."40-eth1".networkConfig.MulticastDNS = true;
    };

    # A LAN client looking for the services, like a TV or phone app would
    client = {pkgs, ...}: {
      services.avahi = {
        enable = true;
        openFirewall = true;
      };
      environment.systemPackages = [pkgs.avahi pkgs.curl pkgs.tcpdump];
    };
  };

  # resolved's MulticastDNS is checked when the configuration is evaluated
  testScript = assert lib.assertMsg (!warnsAboutMulticastDNS null)
  "warned about MulticastDNS, but it isn't set";
  assert lib.assertMsg (warnsAboutMulticastDNS "no")
  "didn't warn about MulticastDNS=no";
  assert lib.assertMsg (warnsAboutMulticastDNS "resolve")
  "didn't warn about MulticastDNS=resolve";
  assert lib.assertMsg (warnsAboutMulticastDNS false)
  "didn't warn about MulticastDNS=false";
  assert lib.assertMsg (!warnsAboutMulticastDNS "yes")
  "warned about MulticastDNS=yes";
  assert lib.assertMsg (!warnsAboutMulticastDNS true)
  "warned about MulticastDNS=true"; ''
    def ip_of(machine):
        return machine.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1").strip()

    def find_announcement(name):
        """Fields of the resolved IPv4 announcement with this instance name"""
        # =;iface;protocol;name;type;domain;hostname;address;port;txt
        # avahi-browse escapes spaces as \032
        escaped = name.replace(" ", "\\032")

        import time
        deadline = time.monotonic() + 120
        while True:
            out = client.succeed("avahi-browse --resolve --parsable --terminate _testweb._tcp")
            for line in out.splitlines():
                fields = line.split(";")
                if fields[0] == "=" and fields[2] == "IPv4" and fields[3] == escaped:
                    return fields
            assert time.monotonic() < deadline, f"no announcement named {name!r}:\n{out}"
            time.sleep(2)

    start_all()
    client.wait_for_unit("avahi-daemon.service")

    servers = [server, servernm, servernd]

    for machine in servers:
        machine.wait_for_unit("systemd-resolved.service")
        machine.wait_for_unit("wg.service")
        machine.wait_for_unit("web.service")
        machine.wait_for_open_port(3000, "192.168.15.1")

    with subtest("without a network manager, the LAN link uses resolved's global mDNS setting"):
        server.succeed("resolvectl mdns eth1 | grep -E ': yes$'")

    with subtest("NetworkManager connections use resolved's global mDNS setting"):
        servernm.wait_until_succeeds("nmcli -t -f GENERAL.STATE connection show lan | grep activated", timeout=60)
        servernm.succeed("nmcli -g connection.mdns connection show lan | grep -x -- -1")
        servernm.wait_until_succeeds("resolvectl mdns eth1 | grep -E ': yes$'", timeout=60)

    with subtest("systemd-networkd passes the LAN network's mDNS setting to resolved"):
        servernd.wait_until_succeeds("resolvectl mdns eth1 | grep -E ': yes$'", timeout=60)

    # Forget anything announced while the servers were starting, so only
    # current answers count
    client.succeed("systemctl restart avahi-daemon.service")
    client.wait_for_unit("avahi-daemon.service")

    for machine in servers:
        with subtest(f"{machine.name}: announced with the host's address and mapped port"):
            fields = find_announcement(f"Web on {machine.name}")
            address, port, txt = fields[7], fields[8], fields[9]
            assert address == ip_of(machine), f"announced {address}, host is {ip_of(machine)}: {fields}"
            assert port == "3000", fields
            assert '"path=/"' in txt, fields

        with subtest(f"{machine.name}: the announced address reaches the service in the namespace"):
            client.succeed(f"curl -sf http://{address}:{port}/ | grep 'hello from the namespace'")

        with subtest(f"{machine.name}: nothing in the namespace sends mDNS"):
            # The kill switch still drops new outgoing veth traffic; the host announces
            machine.fail("ip netns exec wg ss -ulpn | grep ':5353 '")

    with subtest("a NetworkManager connection limited to resolving doesn't announce"):
        # As the README describes for connections that shouldn't announce
        servernm.succeed(
          "nmcli connection modify lan connection.mdns resolve",
          "nmcli connection up lan")
        servernm.wait_until_succeeds("resolvectl mdns eth1 | grep -E ': resolve$'", timeout=60)

        # Forget earlier answers, then record what servernm sends while the
        # client looks for the services
        client.succeed("systemctl restart avahi-daemon.service")
        client.wait_for_unit("avahi-daemon.service")
        client.succeed(
          f"(timeout 60 tcpdump -n -l -i eth1 udp port 5353 and src host {ip_of(servernm)}"
          " > /tmp/servernm-mdns.txt 2>&1 &)",
          "sleep 2")

        # The other servers are found, so the client is browsing
        find_announcement("Web on server")
        find_announcement("Web on servernd")
        out = client.succeed("avahi-browse --resolve --parsable --terminate _testweb._tcp")
        assert "servernm" not in out, out

        client.wait_until_succeeds("! pgrep -x tcpdump", timeout=90)
        sent = client.succeed("cat /tmp/servernm-mdns.txt")
        assert "224.0.0.251.5353" not in sent, sent
  '';
}
