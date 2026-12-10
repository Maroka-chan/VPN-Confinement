{lib, ...}: {
  name = "VPN-Confinement Tests";

  nodes = let
    base = {
      environment.etc = let
        config = ''
          [Interface]
          PrivateKey = 8PZQ8felOfsPGDaAPdHaJlkf0hcCn6JGhU1DJq5Ts3M=
          Address = 10.100.0.2/24
          DNS = 1.1.1.1

          [Peer]
          PublicKey = ObYLOQ9jBDhE2a/Jxgzg3f+Navp0rXjkctKCelb0xEI=
          AllowedIPs = 0.0.0.0/0
          Endpoint = 127.0.0.1:51820
        '';
      in {
        "wireguard/wg0.conf".text = config;
        "wireguard/wireguardconfiguration.txt".text = config;
      };
    };

    basicNetns = {
      vpnNamespaces.wg = {
        enable = true;
        allowedIngress = [
          "192.168.0.0/24"
          "10.0.0.0/8"
          "127.0.0.1"
          "fd25:9ab6:6133::/64"
          "::"
        ];
        # 172.16.0.99 and fd25:9ab6:6134::99 are deliberately outside the
        # allowedIngress subnets, so they prove allowedEgress installs its
        # own routes. 10.0.0.0/8 deliberately duplicates an allowedIngress
        # entry, so it proves the overlap cannot fail the start script.
        allowedEgress = [
          "172.16.0.99"
          "fd25:9ab6:6134::99"
          "10.0.0.0/8"
          # the test driver numbers every machine as 192.168.1.x on the
          # shared vlan. fdc0:1::/64 is a static ULA assigned to eth1 on
          # two machines below. both back the end-to-end LAN egress pings.
          "192.168.1.0/24"
          "fdc0:1::/64"
          # Including the bridge addresses (default values) to prove
          # they do not produce self-referential routes that poison
          # other resolutions, but also allow for routing back to the host.
          "192.168.15.5"
          "fd93:9701:1d00::1"
          # The same addresses, written differently
          "192.168.15.5/32"
          "FD93:9701:1d00:0::1/128"
        ];
        # Test unconventional name for config file
        wireguardConfigFile = "/etc/wireguard/wireguardconfiguration.txt";
        portMappings = [
          # bare port, coerced to a symmetric tcp mapping
          9091
          # the explicit form still works
          {
            from = 9092;
            to = 9092;
          }
        ];
        # Distinct ports per protocol, so a rule with the wrong
        # protocol is detectable
        vpn.allowedTCPPorts = [60729];
        vpn.allowedUDPPorts = [60730];
      };
    };

    createNode = config: {
      pkgs,
      lib,
      ...
    }: {
      imports = [(import ../modules/vpn-netns.nix)];
      config = lib.mkMerge (config
        ++ [
          base
          # wg, for inspecting the tunnel from the test script
          {environment.systemPackages = [pkgs.wireguard-tools];}
        ]);
    };
  in {
    machine_dhcp = createNode [
      basicNetns
      {
        networking.interfaces.eth1.ipv4.addresses = [
          {
            address = "192.168.0.3";
            prefixLength = 24;
          }
        ];

        # static ULA on the test vlan, used as the masquerade source for
        # the v6 LAN egress ping
        networking.interfaces.eth1.ipv6.addresses = [
          {
            address = "fdc0:1::3";
            prefixLength = 64;
          }
          {
            address = "fd25:9ab6:6133::3";
            prefixLength = 64;
          }
        ];
      }
    ];

    machine_networkd = createNode [
      basicNetns
      {
        networking.useNetworkd = true;
        systemd.network.enable = true;
        networking.useDHCP = false;
        networking.dhcpcd.enable = false;

        # target of the v6 LAN egress ping
        networking.interfaces.eth1.ipv6.addresses = [
          {
            address = "fdc0:1::6";
            prefixLength = 64;
          }
        ];
      }
    ];

    machine_max_name_length = createNode [
      {
        vpnNamespaces.vpnname = {
          enable = true;
          wireguardConfigFile = "/etc/wireguard/wg0.conf";
        };
      }
    ];

    machine_dash_in_name = createNode [
      {
        vpnNamespaces.vpn-nam = {
          enable = true;
          wireguardConfigFile = "/etc/wireguard/wg0.conf";
        };
      }
    ];

    machine_renamed_option = createNode [
      {
        vpnNamespaces.wg = {
          enable = true;
          wireguardConfigFile = "/etc/wireguard/wg0.conf";
          # deliberately uses the pre-rename option name, so this machine
          # proves the mkRenamedOptionModule alias keeps old configs working
          accessibleFrom = ["192.168.0.0/24"];

          # deprecated openVPNPorts, covering every protocol value. The
          # vpn.allowedTCPPorts entry proves both forms merge.
          openVPNPorts = [
            {port = 50001;} # default protocol, tcp
            {
              port = 50002;
              protocol = "udp";
            }
            {
              port = 50003;
              protocol = "both";
            }
          ];
          vpn.allowedTCPPorts = [50004];
        };

        # uses the pre-rename service option names. Never started (no
        # wantedBy); it only exists for the evaluation-time checks.
        systemd.services.demo = {
          script = "sleep infinity";
          vpnconfinement.enable = true;
          vpnconfinement.vpnnamespace = "wg";
        };
      }
    ];

    machine_arbitrary_config_name = createNode [
      {
        vpnNamespaces.vpn-nam = {
          enable = true;
          wireguardConfigFile = "/etc/wireguard/wireguardconfiguration.txt";
        };
      }
    ];

    machine_resolved = createNode [
      basicNetns
      {
        # services.resolved changes services.resolvconf.package
        # resulting in the resolvconf directory not being created.
        # Making the directory inaccessible fails if it does not exist,
        # so this test makes sure it does not fail when using resolved.

        services.resolved.enable = true;
        services.prowlarr.enable = true;

        systemd.services.prowlarr = {
          vpnConfinement.enable = true;
          vpnConfinement.vpnNamespace = "wg";
        };
      }
    ];

    machine_no_namespaces = createNode [
      {
        # Tests that the module does not fail even when
        # no vpnnamespaces are defined.
        #
        # The additional addresses make this machine a reachable LAN peer
        # outside allowedEgress for the kill switch tests below.
        networking.interfaces.eth1 = {
          ipv4.addresses = [
            {
              address = "192.168.0.6";
              prefixLength = 24;
            }
          ];
          ipv6.addresses = [
            {
              address = "fd25:9ab6:6133::6";
              prefixLength = 64;
            }
          ];
        };
      }
    ];

    machine_ipv6_disabled = createNode [
      basicNetns
      {
        networking.enableIPv6 = false;
      }
    ];

    # The endpoint is a hostname that doesn't resolve at boot. The
    # namespace and confined services must start anyway, and the tunnel
    # must be configured once the name resolves.
    machine_hostname_endpoint = createNode [
      {
        environment.etc."wireguard/hostname.conf".text = ''
          [Interface]
          PrivateKey = 8PZQ8felOfsPGDaAPdHaJlkf0hcCn6JGhU1DJq5Ts3M=
          Address = 10.100.0.2/24
          DNS = 1.1.1.1

          [Peer]
          PublicKey = ObYLOQ9jBDhE2a/Jxgzg3f+Navp0rXjkctKCelb0xEI=
          AllowedIPs = 0.0.0.0/0
          Endpoint = vpn.example.test:51820
        '';

        vpnNamespaces.wg = {
          enable = true;
          wireguardConfigFile = "/etc/wireguard/hostname.conf";
        };

        systemd.services.confined = {
          wantedBy = ["multi-user.target"];
          script = "sleep infinity";
          vpnConfinement.enable = true;
          vpnConfinement.vpnNamespace = "wg";
        };
      }
    ];

    # Reconfigures the namespace while a confined service runs in it
    machine_reload = createNode [
      {
        # mode makes it a copy instead of a store symlink, so the test can
        # change it at runtime
        environment.etc."wireguard/reload.conf" = {
          mode = "0600";
          text = ''
            [Interface]
            PrivateKey = 8PZQ8felOfsPGDaAPdHaJlkf0hcCn6JGhU1DJq5Ts3M=
            Address = 10.100.0.2/24
            DNS = 1.1.1.1

            [Peer]
            PublicKey = ObYLOQ9jBDhE2a/Jxgzg3f+Navp0rXjkctKCelb0xEI=
            AllowedIPs = 0.0.0.0/0
            Endpoint = 192.0.2.1:51820
          '';
        };

        vpnNamespaces.wg = {
          enable = true;
          wireguardConfigFile = "/etc/wireguard/reload.conf";
          allowedIngress = ["192.168.0.0/24" "fd25:9ab6:6133::/64"];
          allowedEgress = ["172.16.0.99" "fd25:9ab6:6134::99"];
          portMappings = [9091];
          vpn.allowedTCPPorts = [60729];
        };

        systemd.services.confined = {
          wantedBy = ["multi-user.target"];
          script = "sleep infinity";
          vpnConfinement.enable = true;
          vpnConfinement.vpnNamespace = "wg";
        };

        # The same machine with changed namespace options, to switch to
        specialisation.changed.configuration = {
          vpnNamespaces.wg = {
            allowedEgress = lib.mkForce ["172.16.0.100" "fd25:9ab6:6134::99"];
            portMappings = lib.mkForce [9091 9093];
            vpn.allowedTCPPorts = lib.mkForce [60731];
          };
        };

        # The same machine with only the namespace's address changed
        specialisation.newAddress.configuration = {
          vpnNamespaces.wg.namespaceAddress = "192.168.15.10";
        };
      }
    ];

    # The endpoint is an IP address that is never reachable. Configuring
    # WireGuard doesn't need the endpoint, so the tunnel service completes.
    # The endpoint hostname has an IPv4 and an IPv6 address. The WireGuard
    # address includes IPv6, so the namespace routes IPv6 into the tunnel,
    # but the host has no route to the endpoint's IPv6 address. The
    # encrypted traffic leaves from the host, so the endpoint must be IPv4,
    # as wg-quick would pick.
    machine_dual_stack_endpoint = createNode [
      {
        environment.etc."wireguard/dual-stack.conf".text = ''
          [Interface]
          PrivateKey = 8PZQ8felOfsPGDaAPdHaJlkf0hcCn6JGhU1DJq5Ts3M=
          Address = 10.100.0.2/24, 2001:db8:100::2/64
          DNS = 1.1.1.1

          [Peer]
          PublicKey = ObYLOQ9jBDhE2a/Jxgzg3f+Navp0rXjkctKCelb0xEI=
          AllowedIPs = 0.0.0.0/0, ::/0
          Endpoint = vpn.example.test:51820
        '';

        networking.hosts = {
          "192.0.2.1" = ["vpn.example.test"];
          "2001:db8:ffff::1" = ["vpn.example.test"];
        };

        vpnNamespaces.wg = {
          enable = true;
          wireguardConfigFile = "/etc/wireguard/dual-stack.conf";
        };
      }
    ];

    machine_unreachable_endpoint = createNode [
      {
        environment.etc."wireguard/unreachable.conf".text = ''
          [Interface]
          PrivateKey = 8PZQ8felOfsPGDaAPdHaJlkf0hcCn6JGhU1DJq5Ts3M=
          Address = 10.100.0.2/24
          DNS = 1.1.1.1

          [Peer]
          PublicKey = ObYLOQ9jBDhE2a/Jxgzg3f+Navp0rXjkctKCelb0xEI=
          AllowedIPs = 0.0.0.0/0
          Endpoint = 192.0.2.1:51820
        '';

        vpnNamespaces.wg = {
          enable = true;
          wireguardConfigFile = "/etc/wireguard/unreachable.conf";
        };

        # A host route to the endpoint with a distinct MTU, so the test can
        # tell that MTU detection looks up the route on the host, like
        # wg-quick, and not inside the namespace
        networking.interfaces.eth1.ipv4.routes = [
          {
            address = "192.0.2.1";
            prefixLength = 32;
            options.mtu = "1400";
          }
        ];

        systemd.services.confined = {
          wantedBy = ["multi-user.target"];
          script = "sleep infinity";
          vpnConfinement.enable = true;
          vpnConfinement.vpnNamespace = "wg";
        };
      }
    ];
  };

  testScript = {nodes, ...}: let
    hasWarning = node: option: lib.any (lib.hasInfix option) node.warnings;
  in
    # Deprecation warnings are checked at evaluation time, before any VM boots
    assert lib.assertMsg (hasWarning nodes.machine_renamed_option "openVPNPorts")
    "expected an openVPNPorts deprecation warning on machine_renamed_option";
    assert lib.assertMsg (hasWarning nodes.machine_renamed_option "accessibleFrom")
    "expected an accessibleFrom rename warning on machine_renamed_option";
    assert lib.assertMsg (!hasWarning nodes.machine_dhcp "openVPNPorts")
    "unexpected openVPNPorts warning on machine_dhcp";
    assert lib.assertMsg (!hasWarning nodes.machine_dhcp "accessibleFrom")
    "unexpected accessibleFrom warning on machine_dhcp";
    assert lib.assertMsg (hasWarning nodes.machine_renamed_option "vpnconfinement")
    "expected a vpnconfinement rename warning on machine_renamed_option";
    assert lib.assertMsg (!hasWarning nodes.machine_resolved "vpnconfinement")
    "unexpected vpnconfinement warning on machine_resolved";
    assert lib.assertMsg nodes.machine_renamed_option.systemd.services.demo.vpnConfinement.enable
    "expected vpnconfinement.enable to set vpnConfinement.enable"; ''
    start_all()

    def wait_for_tunnel(machine, ns="wg"):
        """Waits until the tunnel service has configured the peers."""
        machine.wait_until_succeeds(
          f'[ "$(systemctl show -p SubState --value {ns}-tunnel.service)" = exited ]',
          timeout=90)
        machine.succeed(f"ip netns exec {ns} wg show {ns}0 peers | grep -q .")

    machine_dhcp.wait_for_unit("wg.service")
    wait_for_tunnel(machine_dhcp)

    machine_dhcp.succeed('[ $(cat /sys/class/net/wg-br/operstate) == "up" ]')
    machine_dhcp.succeed(
      '[ $(cat /sys/class/net/veth-wg-br/operstate) == "up" ]')
    machine_dhcp.succeed(
      '[ $(ip netns exec wg cat /sys/class/net/veth-wg/operstate) == "up" ]')

    with subtest("vpn.allowedTCPPorts/allowedUDPPorts open the right protocol"):
        for fw in ["iptables", "ip6tables"]:
            rules = machine_dhcp.succeed(f"ip netns exec wg {fw} -S INPUT")
            assert "-A INPUT -i wg0 -p tcp -m tcp --dport 60729 -j ACCEPT" in rules, rules
            assert "-A INPUT -i wg0 -p udp -m udp --dport 60730 -j ACCEPT" in rules, rules
            assert "-p udp -m udp --dport 60729" not in rules, rules
            assert "-p tcp -m tcp --dport 60730" not in rules, rules

    with subtest("a bare port in portMappings becomes a symmetric tcp mapping"):
        rules = machine_dhcp.succeed("iptables -t nat -S wg-prerouting")
        assert "-p tcp -m tcp --dport 9091 -j DNAT --to-destination 192.168.15.1:9091" in rules, rules
        assert "-p udp -m udp --dport 9091" not in rules, rules
        assert "-p tcp -m tcp --dport 9092 -j DNAT --to-destination 192.168.15.1:9092" in rules, rules

    # allowedEgress installs a route via the bridge and an accept that
    # precedes the veth NEW drop, for v4 and v6
    machine_dhcp.succeed(
      'ip netns exec wg ip route get 172.16.0.99 | grep -q "via 192.168.15.5"')
    machine_dhcp.succeed(
      'ip netns exec wg ip route get fd25:9ab6:6134::99 | grep -q "via fd93:9701:1d00::1"')

    # Bridge addresses should not exist in the routing table, they are
    # inherently reachable via veth. A self-referential ipv6 route would prevent
    # other ipv6 routes from being routable.
    machine_dhcp.fail(
      'ip netns exec wg ip -6 route show fd93:9701:1d00::1 | grep -q "fd93:9701:1d00::1 via fd93:9701:1d00::1"')
    machine_dhcp.fail(
      'ip netns exec wg ip route show 192.168.15.5 | grep -q "192.168.15.5 via 192.168.15.5"')

    egress_rules = machine_dhcp.succeed("ip netns exec wg iptables -S OUTPUT")
    assert egress_rules.index("-d 172.16.0.99/32") < egress_rules.index("--ctstate NEW -j DROP")

    egress_rules_v6 = machine_dhcp.succeed("ip netns exec wg ip6tables -S OUTPUT")
    assert egress_rules_v6.index("-d fd25:9ab6:6134::99/128") < egress_rules_v6.index("--ctstate NEW -j DROP")

    # allowedEgress masquerades namespace traffic on the host, so LAN
    # machines beyond the host can route replies back
    machine_dhcp.succeed(
      "iptables -t nat -S wg-postrouting | grep -q -- '-d 172.16.0.99/32.*-j MASQUERADE'")
    machine_dhcp.succeed(
      "ip6tables -t nat -S wg-postrouting | grep -q -- '-d fd25:9ab6:6134::99/128.*-j MASQUERADE'")

    machine_networkd.wait_for_unit("wg.service")

    machine_networkd.succeed(
      '[ $(cat /sys/class/net/wg-br/operstate) == "up" ]')
    machine_networkd.succeed(
      '[ $(cat /sys/class/net/veth-wg-br/operstate) == "up" ]')
    machine_networkd.succeed(
      '[ $(ip netns exec wg cat /sys/class/net/veth-wg/operstate) == "up" ]')

    # LAN egress, end to end: reach another machine on the test vlan from
    # inside the netns. The peer has no route back to the namespace
    # subnet, so replies only arrive if the host forwarded and
    # masqueraded the traffic.
    peer_v4 = machine_networkd.succeed(
      "ip -4 -o addr show eth1 scope global | awk 'NR==1 {print $4}' | cut -d/ -f1"
    ).strip()
    machine_dhcp.wait_until_succeeds(
      f"ip netns exec wg ping -c 1 -W 2 {peer_v4}", timeout=60)
    machine_dhcp.wait_until_succeeds(
      "ip netns exec wg ping -c 1 -W 2 fdc0:1::6", timeout=60)

    def kill_switch_packets(firewall):
        rules = machine_dhcp.succeed(
            f"ip netns exec wg {firewall} -L OUTPUT -v -n -x"
        )
        matches = [
            fields
            for line in rules.splitlines()
            if len(fields := line.split()) >= 7
            and fields[2] == "DROP"
            and fields[6] == "veth-wg"
        ]
        assert len(matches) == 1, rules
        return int(matches[0][0])

    # Give the blocked LAN peer an explicit return path. A failed ping can
    # therefore be attributed to the namespace firewall rather than routing.
    machine_no_namespaces.succeed(
      "ip route add 192.168.15.0/24 via 192.168.0.3")
    machine_no_namespaces.succeed(
      "ip -6 route add fd93:9701:1d00::/64 via fd25:9ab6:6133::3")

    with subtest("IPv4 LAN egress outside allowedEgress is blocked"):
        machine_dhcp.succeed("ip netns exec wg iptables -Z OUTPUT")
        machine_dhcp.fail(
          "ip netns exec wg ping -c 1 -W 2 192.168.0.6")
        assert kill_switch_packets("iptables") > 0

    with subtest("IPv4 LAN peer is otherwise reachable"):
        machine_dhcp.succeed(
          "ip netns exec wg iptables -I OUTPUT 1 -o veth-wg -d 192.168.0.6 -j ACCEPT")
        machine_dhcp.wait_until_succeeds(
          "ip netns exec wg ping -c 1 -W 2 192.168.0.6", timeout=60)
        machine_dhcp.succeed(
          "ip netns exec wg iptables -D OUTPUT -o veth-wg -d 192.168.0.6 -j ACCEPT")

    with subtest("IPv6 LAN egress outside allowedEgress is blocked"):
        machine_dhcp.succeed("ip netns exec wg ip6tables -Z OUTPUT")
        machine_dhcp.fail(
          "ip netns exec wg ping -c 1 -W 2 fd25:9ab6:6133::6")
        assert kill_switch_packets("ip6tables") > 0

    with subtest("IPv6 LAN peer is otherwise reachable"):
        machine_dhcp.succeed(
          "ip netns exec wg ip6tables -I OUTPUT 1 -o veth-wg -d fd25:9ab6:6133::6 -j ACCEPT")
        machine_dhcp.wait_until_succeeds(
          "ip netns exec wg ping -c 1 -W 2 fd25:9ab6:6133::6", timeout=60)
        machine_dhcp.succeed(
          "ip netns exec wg ip6tables -D OUTPUT -o veth-wg -d fd25:9ab6:6133::6 -j ACCEPT")

    machine_max_name_length.wait_for_unit("vpnname.service")

    machine_max_name_length.succeed(
      '[ $(cat /sys/class/net/vpnname-br/operstate) == "up" ]')
    machine_max_name_length.succeed(
      '[ $(cat /sys/class/net/veth-vpnname-br/operstate) == "up" ]')
    machine_max_name_length.succeed(
      '[ $(ip netns exec vpnname \
        cat /sys/class/net/veth-vpnname/operstate) == "up" ]')

    machine_dash_in_name.wait_for_unit("vpn-nam.service")

    machine_renamed_option.wait_for_unit("wg.service")
    machine_renamed_option.succeed(
      'ip netns exec wg ip route get 192.168.0.1 | grep -q "via 192.168.15.5"')

    with subtest("deprecated openVPNPorts is converted to vpn.allowed*Ports"):
        rules = machine_renamed_option.succeed("ip netns exec wg iptables -S INPUT")
        for proto, port in [
            ("tcp", 50001),
            ("udp", 50002),
            ("tcp", 50003),
            ("udp", 50003),
            ("tcp", 50004),
        ]:
            assert f"-A INPUT -i wg0 -p {proto} -m {proto} --dport {port} -j ACCEPT" in rules, rules
        assert "-p udp -m udp --dport 50001" not in rules, rules
        assert "-p tcp -m tcp --dport 50002" not in rules, rules

    machine_dash_in_name.succeed(
      '[ $(cat /sys/class/net/vpn-nam-br/operstate) == "up" ]')
    machine_dash_in_name.succeed(
      '[ $(cat /sys/class/net/veth-vpn-nam-br/operstate) == "up" ]')
    machine_dash_in_name.succeed(
      '[ $(ip netns exec vpn-nam \
        cat /sys/class/net/veth-vpn-nam/operstate) == "up" ]')

    machine_resolved.wait_for_unit("wg.service")
    machine_resolved.wait_for_unit("prowlarr.service")

    machine_resolved.succeed(
      '[ $(cat /sys/class/net/wg-br/operstate) == "up" ]')
    machine_resolved.succeed(
      '[ $(cat /sys/class/net/veth-wg-br/operstate) == "up" ]')
    machine_resolved.succeed(
      '[ $(ip netns exec wg cat /sys/class/net/veth-wg/operstate) == "up" ]')

    machine_ipv6_disabled.wait_for_unit("wg.service")
    wait_for_tunnel(machine_ipv6_disabled)

    with subtest("confined services start while the endpoint doesn't resolve"):
        machine_hostname_endpoint.wait_for_unit("wg.service")
        machine_hostname_endpoint.wait_for_unit("confined.service")
        machine_hostname_endpoint.wait_until_succeeds(
          "journalctl -u wg-tunnel.service | grep -q 'Failed to configure wg0'",
          timeout=60)
        machine_hostname_endpoint.succeed(
          '[ "$(systemctl show -p SubState --value wg-tunnel.service)" = running ]')
        peers = machine_hostname_endpoint.succeed(
          "ip netns exec wg wg show wg0 peers")
        assert peers.strip() == "", peers
        # Without peers, traffic routed into the tunnel goes nowhere
        machine_hostname_endpoint.fail(
          "ip netns exec wg ping -c 1 -W 2 1.1.1.1")

    with subtest("stopping the tunnel before it's configured succeeds"):
        machine_hostname_endpoint.succeed("systemctl stop wg-tunnel.service")
        machine_hostname_endpoint.succeed(
          '[ "$(systemctl show -p Result --value wg-tunnel.service)" = success ]')
        machine_hostname_endpoint.succeed("systemctl start wg-tunnel.service")

    with subtest("the tunnel is configured once the endpoint resolves"):
        # /etc/hosts is a read-only store symlink, replace it with a copy
        machine_hostname_endpoint.succeed(
          'cp --remove-destination "$(readlink -f /etc/hosts)" /etc/hosts',
          "echo '192.0.2.1 vpn.example.test' >> /etc/hosts")
        wait_for_tunnel(machine_hostname_endpoint)
        endpoints = machine_hostname_endpoint.succeed(
          "ip netns exec wg wg show wg0 endpoints")
        assert "192.0.2.1:51820" in endpoints, endpoints
        machine_hostname_endpoint.succeed("systemctl is-active confined.service")

    with subtest("an unreachable IP endpoint doesn't block the tunnel service"):
        machine_unreachable_endpoint.wait_for_unit("confined.service")
        wait_for_tunnel(machine_unreachable_endpoint)
        endpoints = machine_unreachable_endpoint.succeed(
          "ip netns exec wg wg show wg0 endpoints")
        assert "192.0.2.1:51820" in endpoints, endpoints

    with subtest("only the tunnel service waits for network-online.target"):
        ns_deps = machine_unreachable_endpoint.succeed(
          "systemctl show wg.service -p After -p Wants")
        assert "network-online.target" not in ns_deps, ns_deps
        tunnel_deps = machine_unreachable_endpoint.succeed(
          "systemctl show wg-tunnel.service -p After -p Wants")
        assert tunnel_deps.count("network-online.target") == 2, tunnel_deps

    with subtest("the MTU is derived from the host route to the endpoint"):
        # host route MTU 1400, minus 80 bytes of WireGuard overhead
        mtu = machine_unreachable_endpoint.succeed(
          "ip netns exec wg cat /sys/class/net/wg0/mtu").strip()
        assert mtu == "1320", f"expected MTU 1320, got {mtu}"

    with subtest("stopping the tunnel removes the peers but keeps the namespace"):
        mtu = machine_unreachable_endpoint.succeed(
          "ip netns exec wg cat /sys/class/net/wg0/mtu").strip()
        machine_unreachable_endpoint.succeed("systemctl stop wg-tunnel.service")
        peers = machine_unreachable_endpoint.succeed(
          "ip netns exec wg wg show wg0 peers")
        assert peers.strip() == "", peers
        machine_unreachable_endpoint.succeed("systemctl is-active wg.service")
        machine_unreachable_endpoint.succeed("systemctl is-active confined.service")

    with subtest("restarting the tunnel restores the peers and keeps the MTU"):
        machine_unreachable_endpoint.succeed("systemctl start wg-tunnel.service")
        wait_for_tunnel(machine_unreachable_endpoint)
        new_mtu = machine_unreachable_endpoint.succeed(
          "ip netns exec wg cat /sys/class/net/wg0/mtu").strip()
        assert new_mtu == mtu, f"MTU changed from {mtu} to {new_mtu}"

    with subtest("restarting the namespace also brings the tunnel back"):
        machine_unreachable_endpoint.succeed("systemctl restart wg.service")
        wait_for_tunnel(machine_unreachable_endpoint)

    with subtest("an endpoint hostname resolves like on the host"):
        wait_for_tunnel(machine_dual_stack_endpoint)
        # Take away the host's IPv6 default route, from the test VM's user
        # network, so the host has no route to the endpoint's IPv6 address
        machine_dual_stack_endpoint.succeed(
          "ip -6 route del default",
          "systemctl restart wg-tunnel.service")
        wait_for_tunnel(machine_dual_stack_endpoint)
        # The namespace would pick the IPv6 address, as it routes IPv6 into
        # the tunnel, while the host picks IPv4
        host_first = machine_dual_stack_endpoint.succeed(
          "getent ahosts vpn.example.test").split()[0]
        assert host_first == "192.0.2.1", host_first
        netns_first = machine_dual_stack_endpoint.succeed(
          "ip netns exec wg getent ahosts vpn.example.test").split()[0]
        assert netns_first == "2001:db8:ffff::1", netns_first

        endpoints = machine_dual_stack_endpoint.succeed(
          "ip netns exec wg wg show wg0 endpoints")
        assert "192.0.2.1:51820" in endpoints, endpoints

    machine_reload.wait_for_unit("confined.service")
    wait_for_tunnel(machine_reload)

    def confined_state():
        """The confined service's PID and network namespace."""
        pid = machine_reload.succeed(
          "systemctl show -p MainPID --value confined.service").strip()
        netns = machine_reload.succeed(f"readlink /proc/{pid}/ns/net").strip()
        return pid, netns

    def network_state():
        """Everything the setup script configures, to compare runs."""
        return machine_reload.succeed(
          "ip netns exec wg iptables -S; ip netns exec wg ip6tables -S;"
          " iptables -t nat -S; ip6tables -t nat -S;"
          " ip -4 -n wg rule show; ip -6 -n wg rule show;"
          " ip -4 -n wg route show table all; ip -6 -n wg route show table all;"
          " ip -n wg -o address show; ip -o address show dev wg-br;"
          " cat /etc/netns/wg/resolv.conf")

    with subtest("reloading the namespace keeps confined services in it"):
        state = confined_state()
        assert state[1] == machine_reload.succeed(
          "ip netns exec wg readlink /proc/self/ns/net").strip()
        network = network_state()

        machine_reload.succeed("systemctl reload wg.service")

        assert confined_state() == state, "the confined service was restarted"
        # Reapplying an unchanged configuration changes nothing
        assert network_state() == network, "reloading changed the network state"
        wait_for_tunnel(machine_reload)

    with subtest("a reload removes routes that aren't configured"):
        # Routes the setup script never added, so it can't know them from
        # an earlier run
        machine_reload.succeed(
          "ip -n wg route add 172.16.0.55 via 192.168.15.5",
          "ip -6 -n wg route add fd25:9ab6:6134::55 via fd93:9701:1d00::1",
          "systemctl reload wg.service")
        routes = machine_reload.succeed(
          "ip -n wg route show; ip -6 -n wg route show")
        assert "172.16.0.55" not in routes and "fd25:9ab6:6134::55" not in routes, routes
        # Configured routes and the kernel's subnet routes stay
        assert network_state() == network, "reloading changed the network state"
        # The scratch table used for the comparison is left empty
        scratch = machine_reload.succeed(
          "ip -n wg route show table 51821 2>/dev/null;"
          " ip -6 -n wg route show table 51821 2>/dev/null; true")
        assert scratch.strip() == "", scratch

    with subtest("a reload applies a changed WireGuard config"):
        state = confined_state()
        machine_reload.succeed(
          "sed -i 's/DNS = 1.1.1.1/DNS = 9.9.9.9/; s|10.100.0.2/24|10.100.0.3/24|'"
          " /etc/wireguard/reload.conf",
          "systemctl reload wg.service")
        assert confined_state() == state, "the confined service was restarted"

        # The confined service sees the new resolv.conf through its bind mount
        pid = state[0]
        resolv = machine_reload.succeed(f"cat /proc/{pid}/root/etc/resolv.conf")
        assert "nameserver 9.9.9.9" in resolv and "1.1.1.1" not in resolv, resolv

        dns_fw = machine_reload.succeed("ip netns exec wg iptables -S dns-fw")
        assert "-d 9.9.9.9/32" in dns_fw and "1.1.1.1" not in dns_fw, dns_fw

        addresses = machine_reload.succeed("ip -n wg -o address show dev wg0")
        assert "10.100.0.3/24" in addresses and "10.100.0.2" not in addresses, addresses

    with subtest("switching configurations reloads instead of restarting"):
        state = confined_state()
        machine_reload.succeed(
          "${nodes.machine_reload.system.build.toplevel}/specialisation/changed"
          "/bin/switch-to-configuration test")
        assert confined_state() == state, "the confined service was restarted"

        # New port mapping and allowed VPN port, old allowed VPN port removed
        prerouting = machine_reload.succeed("iptables -t nat -S wg-prerouting")
        assert "--dport 9093 -j DNAT --to-destination 192.168.15.1:9093" in prerouting, prerouting
        assert prerouting.count("-j DNAT") == 2, prerouting
        rules = machine_reload.succeed("ip netns exec wg iptables -S INPUT")
        assert "-A INPUT -i wg0 -p tcp -m tcp --dport 60731 -j ACCEPT" in rules, rules
        assert "--dport 60729" not in rules, rules

        # The removed allowedEgress destination is routed into the tunnel again
        machine_reload.succeed(
          'ip netns exec wg ip route get 172.16.0.100 | grep -q "via 192.168.15.5"',
          'ip netns exec wg ip route get 172.16.0.99 | grep -q "dev wg0"')
        egress = machine_reload.succeed("ip netns exec wg iptables -S OUTPUT")
        assert "-d 172.16.0.100/32" in egress and "172.16.0.99" not in egress, egress
        postrouting = machine_reload.succeed("iptables -t nat -S wg-postrouting")
        assert "-d 172.16.0.100/32" in postrouting and "172.16.0.99" not in postrouting, postrouting

        # The host jumps into the namespace's chains exactly once
        for fw in ["iptables", "ip6tables"]:
            nat = machine_reload.succeed(f"{fw} -t nat -S")
            assert nat.count("-A PREROUTING -j wg-prerouting") == 1, nat
            assert nat.count("-A POSTROUTING -j wg-postrouting") == 1, nat

    with subtest("changing the namespace's address restarts confined services"):
        state = confined_state()
        machine_reload.succeed(
          "${nodes.machine_reload.system.build.toplevel}/specialisation/newAddress"
          "/bin/switch-to-configuration test")
        machine_reload.wait_for_unit("confined.service")
        new_state = confined_state()
        assert new_state[0] != state[0], "the confined service wasn't restarted"
        # The namespace was reloaded, not recreated, and has the new address
        assert new_state[1] == state[1], "the namespace was recreated"
        addresses = machine_reload.succeed("ip -n wg -o address show dev veth-wg")
        assert "192.168.15.10/24" in addresses and "192.168.15.1/" not in addresses, addresses
        prerouting = machine_reload.succeed("iptables -t nat -S wg-prerouting")
        assert "--to-destination 192.168.15.10:9091" in prerouting, prerouting

    with subtest("stopping the namespace stops confined services and removes it"):
        machine_reload.succeed("systemctl stop wg.service")
        machine_reload.fail("systemctl is-active confined.service")
        machine_reload.fail("test -e /run/netns/wg")
        machine_reload.fail("iptables -t nat -S wg-prerouting")

    with subtest("starting succeeds with chains left over from a failed teardown"):
        # What a teardown that fails partway leaves behind (issue #50): the
        # host's nat chains, the jumps into them and a rule
        for fw in ["iptables", "ip6tables"]:
            machine_reload.succeed(
              f"{fw} -t nat -N wg-prerouting",
              f"{fw} -t nat -A PREROUTING -j wg-prerouting",
              f"{fw} -t nat -A wg-prerouting -p tcp -m tcp --dport 1234 -j RETURN",
              f"{fw} -t nat -N wg-postrouting",
              f"{fw} -t nat -A POSTROUTING -j wg-postrouting")

        machine_reload.succeed("systemctl start wg.service")

        for fw in ["iptables", "ip6tables"]:
            nat = machine_reload.succeed(f"{fw} -t nat -S")
            # The leftover chains are reused, not added again
            assert nat.count("-A PREROUTING -j wg-prerouting") == 1, nat
            assert nat.count("-A POSTROUTING -j wg-postrouting") == 1, nat
            # and refilled with the configured rules only
            assert "--dport 1234" not in nat, nat
            assert "--dport 9091" in nat, nat
  '';
}
