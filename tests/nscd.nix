{lib, ...}: let
  # A namespace with a confined service, and vpntunnel for running commands
  # in it as the normal user alice
  common = {pkgs, ...}: {
    imports = [(import ../modules/vpn-netns.nix)];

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

    vpnNamespaces.wg = {
      enable = true;
      wireguardConfigFile = "/etc/wireguard/wg0.conf";
    };

    systemd.services.confined = {
      wantedBy = ["multi-user.target"];
      vpnConfinement = {
        enable = true;
        vpnNamespace = "wg";
      };
      serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
    };

    programs.vpntunnel.enable = true;
    users.users.alice.isNormalUser = true;
    environment.systemPackages = [pkgs.getent];
  };
in {
  name = "VPN-Confinement nscd";

  # The host's nscd resolves names outside the VPN, so confined services
  # and commands run with vpntunnel must not reach it, also not after it
  # restarts or when it's enabled after they started. glibc on NixOS can
  # only use NSS modules, such as systemd's for dynamic users, through nscd,
  # so each namespace runs its own for confined services.
  nodes.machine = {pkgs, ...}: {
    imports = [common];

    services.resolved.enable = true;

    # resolved synthesizes the name _gateway for the default gateway, so the
    # test has a name that only resolved can answer
    networking.defaultGateway = {
      address = "192.168.1.254";
      interface = "eth1";
    };

    # Looks up its own user, like the node program in #36 does to find its
    # home directory
    systemd.services.dynamic = {
      wantedBy = ["multi-user.target"];
      vpnConfinement = {
        enable = true;
        vpnNamespace = "wg";
      };
      path = [pkgs.getent pkgs.coreutils];
      script = ''getent passwd "$(id -u)"'';
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        DynamicUser = true;
      };
    };
  };

  # The host's nsswitch.conf makes nscd ask avahi for .local names
  nodes.avahi = {
    imports = [common];

    services.avahi = {
      enable = true;
      nssmdns4 = true;
      publish = {
        enable = true;
        addresses = true;
      };
    };
  };

  # Boots without nscd, and enables it while confined services and a
  # command run with vpntunnel are running
  nodes.nonscd = {pkgs, ...}: {
    imports = [common];

    services.nscd.enable = false;
    system.nssModules = lib.mkForce [];

    # A confined service that switching configurations never restarts
    systemd.services.kept = {
      wantedBy = ["multi-user.target"];
      restartIfChanged = false;
      vpnConfinement = {
        enable = true;
        vpnNamespace = "wg";
      };
      serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
    };

    specialisation.withNscd.configuration.services.nscd.enable = lib.mkForce true;
  };

  testScript = {nodes, ...}: ''
    def pid_of(node, service):
        return node.succeed(f"systemctl show -p MainPID --value {service}.service").strip()

    def start_vpntunnel(node):
        node.wait_until_succeeds("test -x /run/wrappers/bin/vpntunnel", timeout=60)
        node.succeed("su alice -c '/run/wrappers/bin/vpntunnel wg sleep infinity' >/dev/null 2>&1 &")
        return node.wait_until_succeeds("pgrep -u alice -x sleep").strip()

    # The inode of a socket, or None if there's none
    def socket_inode(node, path, pid=None):
        enter = f"nsenter -t {pid} -m " if pid else ""
        if pid:
            node.succeed(f"{enter}true")
        status, out = node.execute(f"{enter}stat -L -c %i {path}")
        return out.strip() if status == 0 else None

    # Checks which nscd socket each process sees as /run/nscd/socket: the
    # namespace's ("netns"), or none ("hidden"). Never the host's.
    def assert_nscd(node, expected):
        host = socket_inode(node, "/run/nscd/socket")
        netns = socket_inode(node, "/run/nscd-wg/socket")
        for name, (pid, want) in expected.items():
            seen = socket_inode(node, "/run/nscd/socket", pid)
            assert seen is None or seen != host, f"{name} sees the host's nscd"
            if want == "netns":
                assert seen is not None and seen == netns, f"{name}: {seen}, expected {netns}"
            else:
                assert seen is None, f"{name}: {seen}, expected none"

    machine.wait_for_unit("nscd.service")
    machine.wait_for_unit("wg-nscd.service")
    machine.wait_for_unit("confined.service")
    pid = pid_of(machine, "confined")
    in_service = f"nsenter -t {pid} -m -n"
    expected = {
        "confined": (pid, "netns"),
        "vpntunnel": (start_vpntunnel(machine), "netns"),
    }
    as_alice = "su alice -c '/run/wrappers/bin/vpntunnel wg {}'"

    with subtest("a confined service with a dynamic user can look up its user"):
        machine.wait_for_unit("dynamic.service")
        out = machine.succeed("journalctl -b -u dynamic.service -o cat")
        assert any(line.startswith("dynamic:") for line in out.splitlines()), out

    with subtest("the namespace's nscd runs in the namespace"):
        nscd_pid = pid_of(machine, "wg-nscd")
        assert machine.succeed(f"ip netns identify {nscd_pid}").strip() == "wg"

    with subtest("confined services and vpntunnel use the namespace's nscd"):
        assert_nscd(machine, expected)

    with subtest("commands run with vpntunnel can look up dynamic users"):
        # The dynamic user exists while dynamic.service is active, and only
        # an NSS module knows it
        out = machine.succeed(as_alice.format("getent passwd dynamic"))
        assert out.startswith("dynamic:"), out

        machine.succeed(as_alice.format("getent ahosts localhost"))
        machine.fail(as_alice.format("getent ahosts _gateway"))

    with subtest("confined services don't ask resolved"):
        # The host resolves _gateway, through nscd and resolved
        out = machine.succeed("getent ahostsv4 _gateway")
        assert "192.168.1.254" in out, out

        # Lookups work in the confined service, here from /etc/hosts
        machine.succeed(f"{in_service} getent ahosts localhost")

        # But it can't ask resolved, so only the VPN's DNS server is left,
        # which doesn't know _gateway and isn't reachable here
        machine.fail(f"{in_service} getent ahosts _gateway")

    with subtest("user lookups work while host name lookups are stuck"):
        # Once the tunnel is configured, lookups wait for a DNS server that
        # never answers. There are more of them than nsncd has workers.
        machine.wait_until_succeeds('[ "$(systemctl show -p SubState --value wg-tunnel.service)" = exited ]', timeout=90)
        machine.succeed(f"for i in $(seq 40); do {in_service} getent ahosts host$i.test >/dev/null 2>&1 & done")
        machine.sleep(1)
        assert int(machine.succeed("pgrep -c getent")) == 40
        machine.succeed(f"{in_service} timeout 3 getent passwd dynamic")
        assert int(machine.succeed("pgrep -c getent")) == 40
        machine.succeed("pkill getent")

    with subtest("confined services keep using it when it restarts"):
        machine.succeed("systemctl restart wg-nscd.service")
        machine.wait_for_unit("wg-nscd.service")
        machine.wait_until_succeeds("test -S /run/nscd-wg/socket")
        # Fails if the lookup fails
        machine.succeed("systemctl restart dynamic.service")
        assert_nscd(machine, expected)

    with subtest("nothing gets the host's nscd after it restarts"):
        machine.succeed("systemctl restart nscd.service")
        machine.wait_until_succeeds("test -S /run/nscd/socket")
        assert_nscd(machine, expected)
        for name, (pid, _) in expected.items():
            machine.fail(f"nsenter -t {pid} -m -n getent ahostsv4 _gateway")

    with subtest("confined services and vpntunnel don't ask the host's avahi"):
        avahi.wait_for_unit("confined.service")
        avahi.wait_for_unit("wg-nscd.service")
        # The host resolves its own name, through nscd and avahi
        avahi.wait_until_succeeds("getent ahostsv4 avahi.local", timeout=60)
        avahi.fail(f"nsenter -t {pid_of(avahi, 'confined')} -m -n getent ahostsv4 avahi.local")
        avahi.wait_until_succeeds("test -x /run/wrappers/bin/vpntunnel", timeout=60)
        avahi.fail(as_alice.format("getent ahostsv4 avahi.local"))

    # Switching starts new units only for targets that are active already
    nonscd.wait_for_unit("multi-user.target")
    nonscd.wait_for_unit("confined.service")
    nonscd.wait_for_unit("kept.service")

    with subtest("without nscd, its directory exists to be hidden"):
        nonscd.fail("systemctl cat nscd.service")
        nonscd.succeed("test -d /run/nscd")
        kept = pid_of(nonscd, "kept")
        vpntunnel = start_vpntunnel(nonscd)

    with subtest("running services don't get the host's nscd when it's enabled later"):
        nonscd.succeed(
          "${nodes.nonscd.system.build.toplevel}/specialisation/withNscd"
          "/bin/switch-to-configuration test")
        nonscd.wait_for_unit("nscd.service")
        nonscd.wait_for_unit("wg-nscd.service")
        nonscd.wait_until_succeeds("test -S /run/nscd/socket")
        nonscd.wait_until_succeeds("test -S /run/nscd-wg/socket")
        nonscd.wait_for_unit("confined.service")

        assert pid_of(nonscd, "kept") == kept, "kept was restarted"
        assert_nscd(nonscd, {
            # The switch restarts it, as its unit changes
            "confined": (pid_of(nonscd, "confined"), "netns"),
            "kept": (kept, "hidden"),
            # Started while the namespace had no nscd
            "vpntunnel": (vpntunnel, "hidden"),
        })
  '';
}
