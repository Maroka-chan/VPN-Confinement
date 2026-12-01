{pkgs}: netnsName: def: let
  parseWgConfig = import ./wg-config.nix;
in {
  # Configures the WireGuard interface created by the namespace setup. Runs
  # in its own service so confined services can start while this waits for
  # endpoint hostnames to resolve.
  up = pkgs.writeShellApplication {
    name = "${netnsName}-tunnel-up";
    runtimeInputs = with pkgs; [
      iproute2
      wireguard-tools
    ];
    # The shared config parser sets variables this script doesn't use
    excludeShellChecks = ["SC2034"];
    text = ''
      ${parseWgConfig def.wireguardConfigFile}

      # wg resolves endpoint hostnames while parsing the config and gives up
      # on errors it considers permanent, which is what DNS often returns
      # while the network is still coming up. Retry in this loop instead, so
      # the tunnel comes up whenever resolution starts working.
      # WG_ENDPOINT_RESOLUTION_RETRIES=0 turns off wg's own retries, so every
      # failure is logged here.
      delay=1
      until err="$(
        WG_ENDPOINT_RESOLUTION_RETRIES=0 ip netns exec ${netnsName} \
          wg setconf ${netnsName}0 <(printf '%s' "$WG_CONFIG") 2>&1
      )"; do
        echo "Failed to configure ${netnsName}0: $err" >&2
        echo "Retrying in ''${delay}s" >&2
        sleep "$delay"
        delay=$(( delay * 2 > 30 ? 30 : delay * 2 ))
      done
      echo "Configured ${netnsName}0"

      # Set MTU
      mtu=2147483647
      if [[ -n $MTU ]]; then
        mtu="$MTU"
      else
        # Detection below reads the MTU of the interface itself when the
        # endpoint routes through it. Start from WireGuard's default, so
        # restarting this service doesn't shrink the MTU on every run.
        ip -n ${netnsName} link set mtu 1420 dev ${netnsName}0

        while read -r _ endpoint; do
          [[ $endpoint =~ ^\[?([a-z0-9:.]+)\]?:[0-9]+$ ]] || continue
          output="$(ip -n ${netnsName} route get "''${BASH_REMATCH[1]}" || true)"
          if [[ $output =~ mtu\ ([0-9]+) ]]; then
            candidate="''${BASH_REMATCH[1]}"
          elif [[ $output =~ dev\ ([^ ]+) ]] && \
               link_out="$(ip -n ${netnsName} link show dev "''${BASH_REMATCH[1]}")" && \
               [[ $link_out =~ mtu\ ([0-9]+) ]]; then
            candidate="''${BASH_REMATCH[1]}"
          else
            continue
          fi
          (( candidate < mtu )) && mtu="$candidate"
        done < <(ip netns exec ${netnsName} wg show ${netnsName}0 endpoints)

        if [[ $mtu -eq 2147483647 ]]; then
          output="$(ip -n ${netnsName} route show default || true)"
          if [[ $output =~ mtu\ ([0-9]+) ]]; then
            mtu="''${BASH_REMATCH[1]}"
          elif [[ $output =~ dev\ ([^ ]+) ]] && \
               link_out="$(ip -n ${netnsName} link show dev "''${BASH_REMATCH[1]}")" && \
               [[ $link_out =~ mtu\ ([0-9]+) ]]; then
            mtu="''${BASH_REMATCH[1]}"
          fi
        fi

        [[ $mtu -gt 0 && $mtu -lt 2147483647 ]] || mtu=1500
        mtu=$(( mtu - 80 ))
      fi
      ip -n ${netnsName} link set mtu "$mtu" up dev ${netnsName}0
    '';
  };

  # Removes the peers, so stopping the tunnel service cuts connectivity
  # while the namespace and its kill switch stay in place.
  down = pkgs.writeShellApplication {
    name = "${netnsName}-tunnel-down";
    runtimeInputs = with pkgs; [
      iproute2
      wireguard-tools
    ];
    text = ''
      # The namespace may already be gone when the setup service stopped
      ip netns exec ${netnsName} wg show ${netnsName}0 peers 2>/dev/null |
        while read -r peer; do
          ip netns exec ${netnsName} wg set ${netnsName}0 peer "$peer" remove
        done || true
    '';
  };
}
