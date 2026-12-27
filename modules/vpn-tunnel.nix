{pkgs}: netnsName: def: let
  parseWgConfig = import ./wg-config.nix;

  # Not `ip netns exec` or `ip -n`, see vpn-up.nix
  inNetns = "nsenter --net=/run/netns/${netnsName}";
in {
  # Configures the WireGuard interface created by the namespace setup. Runs
  # in its own service so confined services can start while this waits for
  # endpoint hostnames to resolve.
  up = pkgs.writeShellApplication {
    name = "${netnsName}-tunnel-up";
    runtimeInputs = with pkgs; [
      getent
      iproute2
      util-linux
      wireguard-tools
    ];
    # The shared config parser sets variables this script doesn't use
    excludeShellChecks = ["SC2034"];
    text = ''
      ${parseWgConfig def.wireguardConfigFile}

      # Prints the config with each Endpoint hostname replaced by its first
      # address, resolved on the host like wg-quick does. The host sends the
      # encrypted traffic, so the address must be one the host can reach.
      # `wg setconf` orders a hostname's addresses by the routes of the
      # namespace it runs in, and the VPN namespace routes IPv6 into the
      # tunnel, so there it can pick IPv6 even when the host can't reach it.
      resolve_endpoints() {
        local line stripped key value host port addresses address
        shopt -s nocasematch extglob
        while IFS= read -r line; do
          stripped="''${line%%#*}"
          key="''${stripped%%=*}"
          key="''${key##*([[:space:]])}"; key="''${key%%*([[:space:]])}"
          value="''${stripped#*=}"
          value="''${value##*([[:space:]])}"; value="''${value%%*([[:space:]])}"
          host="''${value%:*}"
          port="''${value##*:}"

          # Leave everything but hostnames alone, including IPv4 addresses
          # and bracketed IPv6 addresses
          if [[ $key == Endpoint && $port =~ ^[0-9]+$ && $host != *:* \
                && $host != \[* && ! $host =~ ^[0-9.]+$ ]]; then
            if ! addresses="$(getent ahosts "$host")"; then
              echo "Can't resolve $host" >&2
              return 1
            fi
            address="''${addresses%%[[:space:]]*}"
            if [[ $address == *:* ]]; then
              line="Endpoint = [$address]:$port"
            else
              line="Endpoint = $address:$port"
            fi
          fi
          printf '%s\n' "$line"
        done < <(printf '%s' "$WG_CONFIG")
      }

      configure() {
        local config
        config="$(resolve_endpoints)" || return 1
        ${inNetns} \
          wg setconf ${netnsName}0 <(printf '%s' "$config")
      }

      # Resolving fails while DNS doesn't work yet, for example while the
      # network is still coming up. Retry until it works, so the tunnel comes
      # up then.
      delay=1
      until err="$(configure 2>&1)"; do
        echo "Failed to configure ${netnsName}0: $err" >&2
        echo "Retrying in ''${delay}s" >&2
        sleep "$delay"
        delay=$(( delay * 2 > 30 ? 30 : delay * 2 ))
      done
      echo "Configured ${netnsName}0"

      # Set MTU, like wg-quick's set_mtu_up: the smallest MTU on the path to
      # any endpoint, falling back to the default route, minus 80 bytes of
      # WireGuard overhead.
      #
      # The interface was created in the host namespace before it was moved
      # into ${netnsName}, so its encrypted packets are sent from the host
      # namespace. The routes are therefore looked up on the host, not in
      # ${netnsName}, where everything routes through the tunnel itself.
      mtu=2147483647
      if [[ -n $MTU ]]; then
        mtu="$MTU"
      else
        while read -r _ endpoint; do
          [[ $endpoint =~ ^\[?([a-z0-9:.]+)\]?:[0-9]+$ ]] || continue
          output="$(ip route get "''${BASH_REMATCH[1]}" || true)"
          [[ ( $output =~ mtu\ ([0-9]+) || ( $output =~ dev\ ([^ ]+) && $(ip link show dev "''${BASH_REMATCH[1]}") =~ mtu\ ([0-9]+) ) ) && ''${BASH_REMATCH[1]} -lt $mtu ]] && mtu="''${BASH_REMATCH[1]}"
        done < <(${inNetns} wg show ${netnsName}0 endpoints)

        if [[ $mtu -eq 2147483647 ]]; then
          read -r output < <(ip route show default || true) || true
          [[ ( $output =~ mtu\ ([0-9]+) || ( $output =~ dev\ ([^ ]+) && $(ip link show dev "''${BASH_REMATCH[1]}") =~ mtu\ ([0-9]+) ) ) && ''${BASH_REMATCH[1]} -lt $mtu ]] && mtu="''${BASH_REMATCH[1]}"
        fi

        [[ $mtu -gt 0 && $mtu -lt 2147483647 ]] || mtu=1500
        mtu=$(( mtu - 80 ))
      fi
      ${inNetns} ip link set mtu "$mtu" up dev ${netnsName}0
    '';
  };

  # Removes the peers, so stopping the tunnel service cuts connectivity
  # while the namespace and its kill switch stay in place. Packets routed
  # into the interface are dropped without peers, and the routes stay for
  # the next start.
  down = pkgs.writeShellApplication {
    name = "${netnsName}-tunnel-down";
    runtimeInputs = with pkgs; [
      iproute2
      util-linux
      wireguard-tools
    ];
    text = ''
      # Nothing to remove when the namespace or interface is already gone
      if ! peers="$(${inNetns} wg show ${netnsName}0 peers 2>/dev/null)"; then
        exit 0
      fi

      # Remove all peers in a single call. A failure fails the stop, instead
      # of leaving peers behind unnoticed.
      args=()
      while read -r peer; do
        if [[ -n $peer ]]; then
          args+=( peer "$peer" remove )
        fi
      done <<< "$peers"
      if [[ ''${#args[@]} -gt 0 ]]; then
        ${inNetns} wg set ${netnsName}0 "''${args[@]}"
      fi
    '';
  };
}
