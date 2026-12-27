{
  pkgs,
  lib,
  isIPv6Enabled,
}: netnsName: def: let
  inherit (lib) concatLines deepSeq elem escapeShellArg escapeShellArgs filter network optionals optionalString removeSuffix unique;

  inherit
    (import ./firewall-utils.nix {inherit lib;})
    allowedPortInputRules
    dnatRules
    portMapInputRules
    ;

  inherit (import ../lib/utils.nix {inherit lib;}) isValidIPv4;

  parseWgConfig = import ./wg-config.nix;

  # Runs a command in the namespace. `ip netns exec` and `ip -n` also mount a
  # new /sys, which the kernel refuses in containers that only see part of
  # sysfs, such as systemd-nspawn with private users.
  # Commands therefore still see the host's /sys/class/net and resolv.conf.
  inNetns = "nsenter --net=/run/netns/${netnsName}";

  wgInterface = "${netnsName}0";
  bridge = "${netnsName}-br";
  veth = "veth-${netnsName}";
  vethHost = "veth-${netnsName}-br";

  # A single address in one spelling, so it can be compared. IPv4 addresses
  # lose a /32, and IPv6 addresses with a prefix length of 128 are written
  # out in full and in lowercase. Anything else is returned as is.
  normalizeHost = x:
    if isValidIPv4 x
    then removeSuffix "/32" x
    else let
      parsed = builtins.tryEval (deepSeq (network.ipv6.fromString x) (network.ipv6.fromString x));
    in
      if parsed.success && parsed.value.prefixLength == 128
      then parsed.value.address
      else x;
  bridgeAddresses = map normalizeHost [def.bridgeAddress def.bridgeAddressIPv6];

  # The bridge addresses are on the veth's subnet, so they don't need a
  # route. A route to a bridge address through itself makes the kernel
  # reject every IPv6 route through the bridge added after it.
  routeDestinations =
    filter
    (x: !elem (normalizeHost x) bridgeAddresses)
    (unique (def.allowedEgress ++ def.allowedIngress));
  # Routing table the setup script uses to compare routes. It is empty
  # outside the script.
  scratchTable = "51821";
  ipv4Only = filter isValidIPv4;
  ipv6Only = list: optionals isIPv6Enabled (filter (x: !isValidIPv4 x) list);

  # The namespace's whole filter table, except the dns-fw rules, which
  # depend on the DNS servers in the WireGuard config, and the COMMIT ending
  # the table. Both are appended at runtime. Applying the table with
  # iptables-restore replaces it in one transaction, so the kill switch is
  # never missing, not even while the namespace is reconfigured.
  netnsFilterTable = {
    ipv6,
    allowedEgress,
  }:
    concatLines ([
        "*filter"
        ":INPUT DROP [0:0]"
        ":FORWARD DROP [0:0]"
        ":OUTPUT ACCEPT [0:0]"
        ":dns-fw - [0:0]"
        ":dns-leak - [0:0]"

        "-A INPUT -i lo -j ACCEPT"
        "-A INPUT -m conntrack --ctstate INVALID -j DROP"
        "-A INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
      ]
      ++ optionals ipv6 ["-A INPUT -p ipv6-icmp -j ACCEPT"]
      # Port mappings from the host, and ports opened on the VPN
      ++ portMapInputRules veth def.portMappings
      ++ allowedPortInputRules wgInterface def.vpn.allowedTCPPorts "tcp"
      ++ allowedPortInputRules wgInterface def.vpn.allowedUDPPorts "udp"
      ++ [
        # DNS must never leave through the veth. Policy routing sends it
        # into the tunnel, this drops whatever falls through. Monitor with:
        #   sudo ip netns exec <name> iptables -L dns-leak -v -n
        "-A OUTPUT -o ${veth} -p tcp -m tcp --dport 53 -j dns-leak"
        "-A OUTPUT -o ${veth} -p udp -m udp --dport 53 -j dns-leak"
        # Only allow DNS to the configured servers. DNS uses TCP too, for
        # answers too large for UDP.
        "-A OUTPUT -p udp -m udp --dport 53 -j dns-fw"
        "-A OUTPUT -p tcp -m tcp --dport 53 -j dns-fw"
      ]
      # Destinations reachable outside the tunnel (allowedEgress), exempt
      # from the kill switch below
      ++ map (x: "-A OUTPUT -o ${veth} -d ${x} -j ACCEPT") allowedEgress
      ++ [
        # Kill switch: only replies may leave via the veth
        "-A OUTPUT -o ${veth} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
        "-A OUTPUT -o ${veth} -m conntrack --ctstate NEW -j DROP"

        "-A dns-leak -m limit --limit 1/min -j LOG --log-prefix \"${
          if ipv6
          then "dns-leak6: "
          else "dns-leak: "
        }\""
        "-A dns-leak -j DROP"
      ]);

  # Chains in the host's nat table. Applied with iptables-restore --noflush,
  # which flushes and refills only these chains, in one transaction.
  hostNatChains = {
    namespaceAddress,
    # IPv6 addresses in brackets, for the DNAT target
    dnatAddress ? namespaceAddress,
    allowedEgress,
  }:
    concatLines ([
        "*nat"
        ":${netnsName}-prerouting - [0:0]"
        ":${netnsName}-postrouting - [0:0]"
      ]
      ++ dnatRules "${netnsName}-prerouting" dnatAddress def.portMappings
      # Masquerade namespace-initiated traffic to allowedEgress destinations.
      # Without this, packets leave the host with the private namespace
      # source address. The destination either discards them on arrival
      # (rp_filter, no route back to the source) or accepts them and fails
      # to route its replies, so connections never complete regardless.
      ++ map (x: "-A ${netnsName}-postrouting -s ${namespaceAddress} -d ${x} -j MASQUERADE") allowedEgress
      ++ ["COMMIT"]);

  netnsFilterTableV4 = netnsFilterTable {
    ipv6 = false;
    allowedEgress = ipv4Only def.allowedEgress;
  };
  netnsFilterTableV6 = netnsFilterTable {
    ipv6 = true;
    allowedEgress = ipv6Only def.allowedEgress;
  };
  hostNatChainsV4 = hostNatChains {
    inherit (def) namespaceAddress;
    allowedEgress = ipv4Only def.allowedEgress;
  };
  hostNatChainsV6 = hostNatChains {
    namespaceAddress = def.namespaceAddressIPv6;
    dnatAddress = "[${def.namespaceAddressIPv6}]";
    allowedEgress = ipv6Only def.allowedEgress;
  };
in
  pkgs.writeShellApplication {
    name = "${netnsName}-up";
    runtimeInputs = with pkgs; [
      bash
      sysctl
      iproute2
      util-linux
      iptables
    ];
    # The shared config parser sets variables this script doesn't use
    excludeShellChecks = ["SC2034"];
    # Sets up the namespace, or brings an existing one in line with the
    # configuration. Runs on both start and reload, so it never tears down
    # what already exists: services confined in the namespace keep running.
    text = ''
      # Warn if config is world readable
      if (( ($(stat -c '0%#a' "${def.wireguardConfigFile}") & 0007) != 0 )); then
        echo "Warning: '${def.wireguardConfigFile}' is world readable" >&2
      fi

      # Parse the WireGuard config. The peers are configured separately by
      # ${netnsName}-tunnel.service, so setting up the namespace never waits
      # on the network.
      ${parseWgConfig def.wireguardConfigFile}

      # Throw error when DNS is unset
      if [[ ''${#DNS_SERVERS[@]} -eq 0 ]]; then
        echo "WireGuard configuration error: missing DNS field." >&2
        echo "Please set DNS=<vpn_provided_dns> before continuing." >&2
        exit 1
      fi

      DNS_SERVERS_V4=()
      DNS_SERVERS_V6=()
      for ns in "''${DNS_SERVERS[@]}"; do
        if [[ $ns == *"."* ]]; then
          DNS_SERVERS_V4+=( "$ns" )
        else
          DNS_SERVERS_V6+=( "$ns" )
        fi
      done

      # Makes a network interface's addresses match the addresses passed as
      # arguments: removes the ones that aren't passed and adds the missing
      # ones. Addresses in both are left alone, so connections using them
      # keep working. Link-local addresses, which the kernel adds by itself,
      # are ignored. -n runs the commands in a namespace, for an interface
      # inside it.
      #   sync_addrs [-n <netns>] <interface> <address[/prefix]>...
      sync_addrs() {
        local ip_cmd=( ip ) dev addr current
        if [[ $1 == -n ]]; then ip_cmd=( nsenter --net="/run/netns/$2" ip ); shift 2; fi
        dev="$1"; shift

        local -A wanted=()
        for addr in "$@"; do
          # Same default prefix as `ip address add`
          if [[ $addr != */* ]]; then
            if [[ $addr == *:* ]]; then addr+=/128; else addr+=/32; fi
          fi
          wanted[$addr]=1
        done

        while read -r _ _ _ current _; do
          [[ -n ''${wanted[$current]-} ]] || "''${ip_cmd[@]}" address del "$current" dev "$dev"
        done < <("''${ip_cmd[@]}" -o address show dev "$dev" scope global)

        for addr in "''${!wanted[@]}"; do
          "''${ip_cmd[@]}" address replace "$addr" dev "$dev"
        done
      }

      # Makes the namespace's routes through the bridge exactly the given
      # ones. Routes that stay are updated in place, so they keep working
      # throughout.
      #   sync_bridge_routes <-4|-6> <bridge address> <destination>...
      sync_bridge_routes() {
        local ip_cmd=( ${inNetns} ip "$1" ) via=$2 dst
        shift 2

        # Let the kernel normalize the destinations, by adding them to a
        # scratch table and listing them, so they can be compared with the
        # routes in the main table. The kernel lists 127.0.0.1/32 as
        # 127.0.0.1, for example, and IPv6 addresses in their shortest form.
        local -A wanted=()
        "''${ip_cmd[@]}" route flush table ${scratchTable} 2>/dev/null || true
        for dst in "$@"; do
          "''${ip_cmd[@]}" route replace "$dst" via "$via" table ${scratchTable}
        done
        # The table doesn't exist when there are no destinations
        while read -r dst _; do
          wanted[$dst]=1
        done < <("''${ip_cmd[@]}" route show table ${scratchTable} 2>/dev/null)
        "''${ip_cmd[@]}" route flush table ${scratchTable} 2>/dev/null || true

        # Add or update the configured routes
        for dst in "$@"; do
          case $dst in
            # Would replace the default route through the tunnel. `add`
            # fails loudly on the conflict instead.
            0.0.0.0/0|::/0|default)
              "''${ip_cmd[@]}" route add "$dst" via "$via" ;;
            *)
              "''${ip_cmd[@]}" route replace "$dst" via "$via" ;;
          esac
        done

        # Remove the routes that aren't configured, also when they were added
        # by hand. Only routes added with `ip` (protocol "boot") are removed;
        # the routes the kernel adds for the interfaces' subnets are left
        # alone. The default route through the tunnel was added with `ip`
        # too, but isn't a route through the bridge, so it's kept.
        while read -r dst _; do
          [[ $dst == default || -n ''${wanted[$dst]-} ]] \
            || "''${ip_cmd[@]}" route del "$dst" proto boot
        done < <("''${ip_cmd[@]}" route show proto boot)
      }

      # Sends DNS over a protocol through the tunnel's routing table, unless
      # the rule exists already
      #   ensure_dns_rule <-4|-6> <tcp|udp>
      ensure_dns_rule() {
        ${inNetns} ip "$1" rule show \
          | grep -qF "ipproto $2 dport 53 lookup 51820" \
          || ${inNetns} ip "$1" rule add \
            ipproto "$2" dport 53 lookup 51820 priority 100
      }

      # Prints a dns-fw rule accepting each DNS server, then the final drop.
      # Only DNS traffic enters dns-fw, over UDP or TCP, so the rules match
      # the server alone.
      dns_fw_rules() {
        local server
        for server in "$@"; do
          printf -- '-A dns-fw -d %s -j ACCEPT\n' "$server"
        done
        printf -- '-A dns-fw -j DROP\n'
      }

      # Create the namespace
      [[ -e /run/netns/${netnsName} ]] || ip netns add ${netnsName}

      # Apply the namespace firewall before any interface exists, so it is
      # in place from the start. COMMIT ends the table, which iptables-restore
      # then applies in one step.
      {
        printf '%s' ${escapeShellArg netnsFilterTableV4}
        dns_fw_rules "''${DNS_SERVERS_V4[@]}"
        echo COMMIT
      } | ${inNetns} iptables-restore
      ${optionalString isIPv6Enabled ''
        {
          printf '%s' ${escapeShellArg netnsFilterTableV6}
          dns_fw_rules "''${DNS_SERVERS_V6[@]}"
          echo COMMIT
        } | ${inNetns} ip6tables-restore
      ''}

      # Write resolv.conf into the existing file, if any. Confined services
      # bind mount it, so replacing the file would hide the change from them.
      mkdir -p /etc/netns/${netnsName}
      {
        printf 'nameserver %s\n' "''${DNS_SERVERS[@]}"
        [[ ''${#DNS_SEARCH[@]} -eq 0 ]] || printf 'search %s\n' "''${DNS_SEARCH[*]}"
      } > /etc/netns/${netnsName}/resolv.conf

      # Set up the WireGuard interface. It is created in the host namespace
      # and then moved, so its encrypted traffic leaves through the host.
      if ! ${inNetns} ip link show dev ${wgInterface} &>/dev/null; then
        ip link add ${wgInterface} type wireguard
        ip link set ${wgInterface} netns ${netnsName}
      fi
      sync_addrs -n ${netnsName} ${wgInterface} "''${ADDRESSES[@]}"

      # Bring the interface up without a configuration. Until the tunnel
      # service configures it, packets routed to it are dropped, so confined
      # services get no connectivity rather than leaking around the tunnel.
      ${inNetns} ip link set ${wgInterface} up

      # Start the loopback interface
      ${inNetns} ip link set dev lo up

      # Create a bridge
      ip link show dev ${bridge} &>/dev/null || ip link add ${bridge} type bridge
      sync_addrs ${bridge} ${escapeShellArgs (["${def.bridgeAddress}/24"]
          ++ optionals isIPv6Enabled ["${def.bridgeAddressIPv6}/64"])}
      ip link set dev ${bridge} up

      # Set up veth pair to link namespace with host network
      ip link show dev ${vethHost} &>/dev/null \
        || ip link add ${vethHost} type veth peer name ${veth} netns ${netnsName}
      ip link set ${vethHost} master ${bridge}
      ip link set dev ${vethHost} up

      sync_addrs -n ${netnsName} ${veth} ${escapeShellArgs (["${def.namespaceAddress}/24"]
          ++ optionals isIPv6Enabled ["${def.namespaceAddressIPv6}/64"])}
      ${inNetns} ip link set dev ${veth} up

      # Route everything through the tunnel
      ${inNetns} ip -4 route replace default dev ${wgInterface}
      ${optionalString isIPv6Enabled ''
        ${inNetns} ip -6 route replace default dev ${wgInterface}
      ''}

      # Routes for every destination reachable via the bridge, from both
      # allowedIngress and allowedEgress. Deduplicated so a range appearing
      # in both lists cannot fail the script, while a genuinely conflicting
      # route (a full range colliding with the tunnel default) still fails
      # loudly instead of silently replacing it.
      routes_v4=( ${escapeShellArgs (ipv4Only routeDestinations)} )
      sync_bridge_routes -4 ${def.bridgeAddress} "''${routes_v4[@]}"
      ${optionalString isIPv6Enabled ''
        routes_v6=( ${escapeShellArgs (ipv6Only routeDestinations)} )
        sync_bridge_routes -6 ${def.bridgeAddressIPv6} "''${routes_v6[@]}"
      ''}

      # Force all DNS traffic (port 53 TCP/UDP) through
      # the WireGuard interface via policy routing.
      #
      # Traffic on port 53 uses a separate routing table ('51820')
      # so it always exits through the WireGuard interface.
      # This prevents DNS lookups from passing through the veth pair when the
      # nameserver appears in the main routing table. This in practice means
      # that DNS is not leaked when a nameserver is specified in
      # the 'allowedIngress' option. As a failsafe, the 'dns-leak' chain drops
      # any DNS traffic that falls through to the main table. This can happen
      # if the WireGuard interface or the '51820' route is removed.
      ${inNetns} ip -4 route replace default dev ${wgInterface} table 51820
      ensure_dns_rule -4 udp
      ensure_dns_rule -4 tcp
      ${optionalString isIPv6Enabled ''
        ${inNetns} ip -6 route replace default dev ${wgInterface} table 51820
        ensure_dns_rule -6 udp
        ensure_dns_rule -6 tcp
      ''}

      # Port mappings and allowedEgress masquerading on the host
      printf '%s' ${escapeShellArg hostNatChainsV4} | iptables-restore --noflush
      iptables -t nat -C PREROUTING -j ${netnsName}-prerouting 2>/dev/null \
        || iptables -t nat -A PREROUTING -j ${netnsName}-prerouting
      iptables -t nat -C POSTROUTING -j ${netnsName}-postrouting 2>/dev/null \
        || iptables -t nat -A POSTROUTING -j ${netnsName}-postrouting
      ${optionalString isIPv6Enabled ''
        printf '%s' ${escapeShellArg hostNatChainsV6} | ip6tables-restore --noflush
        ip6tables -t nat -C PREROUTING -j ${netnsName}-prerouting 2>/dev/null \
          || ip6tables -t nat -A PREROUTING -j ${netnsName}-prerouting
        ip6tables -t nat -C POSTROUTING -j ${netnsName}-postrouting 2>/dev/null \
          || ip6tables -t nat -A POSTROUTING -j ${netnsName}-postrouting
      ''}

      # Allow unprivileged ICMP sockets, matching the host setting.
      # Best effort since containers with a restricted gid mapping reject the range.
      ping_group_range="$(cat /proc/sys/net/ipv4/ping_group_range)"
      ${inNetns} sysctl -w net.ipv4.ping_group_range="$ping_group_range" || true
    '';
  }
