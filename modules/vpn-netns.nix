{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit
    (lib)
    mkIf
    mkOption
    mkRenamedOptionModule
    nameValuePair
    mapAttrs'
    optionalString
    concatMap
    attrValues
    ;
  inherit (lib.types) attrsOf submodule;

  isIPv6Enabled = config.networking.enableIPv6;
  optionalIPv6String = x: optionalString isIPv6Enabled x;

  tunnelServiceName = name: "${name}-tunnel";

  # Sets up the namespace, its interfaces and the kill switch. Needs no
  # network, so it isn't ordered after network-online.target, and confined
  # services, which bind to this service, start without waiting for the
  # network or the VPN endpoint.
  #
  # A configuration change reloads this service instead of restarting it.
  # The setup script then reconfigures the existing namespace, so confined
  # services keep running in it. Restarting would recreate the namespace,
  # and confined services can't move into a new namespace without being
  # restarted themselves.
  namespaceToService = name: def:
    assert builtins.stringLength name < 8; let
      vpnUp = import ./vpn-up.nix {inherit pkgs lib isIPv6Enabled;};
      up = "${vpnUp name def}/bin/${name}-up";
    in {
      description = "${name} network namespace";
      wants = ["${tunnelServiceName name}.service"];
      wantedBy = ["multi-user.target"];
      reloadIfChanged = true;

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;

        ExecStart = up;
        ExecReload = up;

        ExecStopPost = let
          vpnDown = import ./vpn-down.nix {inherit pkgs optionalIPv6String;};
        in "${vpnDown name}/bin/${name}-down";
      };
    };

  # Configures WireGuard inside the namespace, retrying until the endpoint
  # resolves. Type=simple, so neither boot nor a rebuild waits for it.
  #
  # Ordered after network-online.target, so the first attempt is likely to
  # succeed when the networking backend has a wait-online service. Without
  # one the target is reached right away, and the retry loop covers it.
  namespaceToTunnelService = name: def: let
    tunnel = import ./vpn-tunnel.nix {inherit pkgs;} name def;
  in rec {
    description = "${name} WireGuard tunnel";
    bindsTo = ["${name}.service"];
    wants = ["network-online.target"];
    after = ["${name}.service" "network-online.target"];
    restartTriggers = with serviceConfig; [
      ExecStart
      ExecStopPost
    ];

    serviceConfig = {
      Type = "simple";
      RemainAfterExit = true;
      ExecStart = "${tunnel.up}/bin/${name}-tunnel-up";
      ExecStopPost = "${tunnel.down}/bin/${name}-tunnel-down";
    };
  };
in {
  imports = [./systemd.nix] ++ [(mkRenamedOptionModule ["vpnnamespaces"] ["vpnNamespaces"])];

  options.vpnNamespaces = mkOption {
    type = attrsOf (submodule [(import ./options.nix)]);
    default = {};
  };

  config = mkIf (config.vpnNamespaces != {}) {
    warnings = concatMap (ns: ns.warnings) (attrValues config.vpnNamespaces);

    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = mkIf isIPv6Enabled 1;

    systemd.services =
      mapAttrs' (n: v: nameValuePair n (namespaceToService n v)) config.vpnNamespaces
      // mapAttrs' (n: v: nameValuePair (tunnelServiceName n) (namespaceToTunnelService n v)) config.vpnNamespaces;

    # Make sure resolvconf path exists
    systemd.tmpfiles.rules = ["d /run/resolvconf 0755 root root"];
  };
}
