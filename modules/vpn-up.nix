{
  pkgs,
  lib,
  isIPv6Enabled,
}: netnsName: def: let
  inherit (lib) concatLines escapeShellArg escapeShellArgs filter optionals optionalString unique;

  inherit
    (import ./firewall-utils.nix {inherit lib;})
    allowedPortInputRules
    dnatRules
    portMapInputRules
    ;

  inherit (import ../lib/utils.nix {inherit lib;}) isValidIPv4;

  parseWgConfig = import ./wg-config.nix;

  wgInterface = "${netnsName}0";
  bridge = "${netnsName}-br";
  veth = "veth-${netnsName}";
  vethHost = "veth-${netnsName}-br";

  routeDestinations = unique (def.allowedEgress ++ def.allowedIngress);
  ipv4Only = filter isValidIPv4;
  ipv6Only = list: optionals isIPv6Enabled (filter (x: !isValidIPv4 x) list);

  # The namespace's whole filter table, except the dns-fw rules, which
  # depend on the DNS servers in the WireGuard config and are appended at
  # runtime. Applying the table with iptables-restore replaces it in one
  # transaction, so the kill switch is never missing, not even while the
  # namespace is reconfigured.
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
        # Only allow DNS to the configured servers
        "-A OUTPUT -p udp -m udp --dport 53 -j dns-fw"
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
      iproute2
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

      # Makes the global addresses of a device exactly the given ones.
      # Addresses that stay are left alone, so connections using them
      # aren't interrupted.
      #   sync_addrs [-n <netns>] <device> <address/prefix>...
      sync_addrs() {
        local ip_cmd=( ip ) dev addr current
        if [[ $1 == -n ]]; then ip_cmd+=( -n "$2" ); shift 2; fi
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

      # Routes a destination through the bridge.
      #   bridge_route <-4|-6> <destination> <bridge address>
      bridge_route() {
        case $2 in
          # Would replace the default route through the tunnel. `add` fails
          # loudly on the conflict instead.
          0.0.0.0/0|::/0|default)
            ip "$1" -n ${netnsName} route add "$2" via "$3" ;;
          *)
            ip "$1" -n ${netnsName} route replace "$2" via "$3" ;;
        esac
      }

      # Sends DNS over a protocol through the tunnel's routing table, unless
      # the rule exists already
      #   ensure_dns_rule <-4|-6> <tcp|udp>
      ensure_dns_rule() {
        ip "$1" -n ${netnsName} rule show \
          | grep -qF "ipproto $2 dport 53 lookup 51820" \
          || ip "$1" -n ${netnsName} rule add \
            ipproto "$2" dport 53 lookup 51820 priority 100
      }

      # Prints a dns-fw rule accepting each DNS server, then the final drop
      dns_fw_rules() {
        local server
        for server in "$@"; do
          printf -- '-A dns-fw -p udp -d %s -j ACCEPT\n' "$server"
        done
        printf -- '-A dns-fw -j DROP\nCOMMIT\n'
      }

      # Create the namespace
      [[ -e /run/netns/${netnsName} ]] || ip netns add ${netnsName}

      # Apply the namespace firewall before any interface exists, so it is
      # in place from the start
      {
        printf '%s' ${escapeShellArg netnsFilterTableV4}
        dns_fw_rules "''${DNS_SERVERS_V4[@]}"
      } | ip netns exec ${netnsName} iptables-restore
      ${optionalString isIPv6Enabled ''
        {
          printf '%s' ${escapeShellArg netnsFilterTableV6}
          dns_fw_rules "''${DNS_SERVERS_V6[@]}"
        } | ip netns exec ${netnsName} ip6tables-restore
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
      if ! ip -n ${netnsName} link show dev ${wgInterface} &>/dev/null; then
        ip link add ${wgInterface} type wireguard
        ip link set ${wgInterface} netns ${netnsName}
      fi
      sync_addrs -n ${netnsName} ${wgInterface} "''${ADDRESSES[@]}"

      # Bring the interface up without a configuration. Until the tunnel
      # service configures it, packets routed to it are dropped, so confined
      # services get no connectivity rather than leaking around the tunnel.
      ip -n ${netnsName} link set ${wgInterface} up

      # Start the loopback interface
      ip -n ${netnsName} link set dev lo up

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
      ip -n ${netnsName} link set dev ${veth} up

      # Route everything through the tunnel
      ip -4 -n ${netnsName} route replace default dev ${wgInterface}
      ${optionalString isIPv6Enabled ''
        ip -6 -n ${netnsName} route replace default dev ${wgInterface}
      ''}

      # Routes for every destination reachable via the bridge, from both
      # allowedIngress and allowedEgress. Deduplicated so a range appearing
      # in both lists cannot fail the script, while a genuinely conflicting
      # route (a full range colliding with the tunnel default) still fails
      # loudly instead of silently replacing it.
      #
      # Routes from a previous run that are no longer configured are listed
      # in a state file and removed afterwards.
      routes_file=/run/vpn-confinement/${netnsName}.routes
      mkdir -p /run/vpn-confinement
      declare -A routes=()
      routes_v4=( ${escapeShellArgs (ipv4Only routeDestinations)} )
      for x in "''${routes_v4[@]}"; do
        bridge_route -4 "$x" ${def.bridgeAddress}
        routes["-4 $x"]=1
      done
      ${optionalString isIPv6Enabled ''
        routes_v6=( ${escapeShellArgs (ipv6Only routeDestinations)} )
        for x in "''${routes_v6[@]}"; do
          bridge_route -6 "$x" ${def.bridgeAddressIPv6}
          routes["-6 $x"]=1
        done
      ''}
      if [[ -f $routes_file ]]; then
        while read -r family x; do
          [[ -n $x && -z ''${routes["$family $x"]-} ]] || continue
          ip "$family" -n ${netnsName} route del "$x" || true
        done < "$routes_file"
      fi
      for route in "''${!routes[@]}"; do
        echo "$route"
      done > "$routes_file"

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
      ip -4 -n ${netnsName} route replace default dev ${wgInterface} table 51820
      ensure_dns_rule -4 udp
      ensure_dns_rule -4 tcp
      ${optionalString isIPv6Enabled ''
        ip -6 -n ${netnsName} route replace default dev ${wgInterface} table 51820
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
    '';
  }
