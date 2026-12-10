{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit
    (lib)
    mkIf
    mkMerge
    mkOption
    mkRenamedOptionModule
    nameValuePair
    mapAttrs'
    mapAttrsToList
    listToAttrs
    optional
    optionalString
    concatMap
    concatStringsSep
    imap0
    any
    hasSuffix
    attrValues
    ;
  inherit (lib.types) attrsOf submodule;

  # DNS-SD services of all namespaces, announced by the host (see the dnssd option)
  dnssdServices = concatMap (x: x) (mapAttrsToList (ns: def:
    imap0 (i: service: {
      inherit ns service;
      inherit (def) portMappings;
      fileName = "vpn-${ns}-${toString i}";
    })
    def.dnssd)
  config.vpnNamespaces);

  dnssdProtocol = service:
    if hasSuffix "._udp" service.type
    then "udp"
    else "tcp";

  # The announced port must be reachable from the LAN, i.e. the host side of a
  # port mapping with a matching protocol
  dnssdPortIsMapped = {
    service,
    portMappings,
    ...
  }:
    any (m: m.from == service.port && (m.protocol == dnssdProtocol service || m.protocol == "both"))
    portMappings;

  # resolved's MulticastDNS setting from the host's configuration, or null if
  # it isn't set. Newer NixOS sets it in services.resolved.settings, older
  # NixOS in services.resolved.extraConfig, where the last assignment wins.
  resolvedMulticastDNS = let
    fromSettings = config.services.resolved.settings.Resolve.MulticastDNS or null;
    # NixOS 26.11 removed extraConfig, and reading a removed option throws
    extraConfig = let
      result = builtins.tryEval (config.services.resolved.extraConfig or "");
    in
      if result.success
      then result.value
      else "";
    assignment = "[[:space:]]*MulticastDNS[[:space:]]*=[[:space:]]*([^[:space:]#]*).*";
    fromExtraConfig =
      lib.findFirst (value: value != null) null
      (map (line: lib.mapNullable lib.head (builtins.match assignment line))
        (lib.reverseList (lib.splitString "\n" extraConfig)));
  in
    if fromSettings != null
    then fromSettings
    else fromExtraConfig;

  # Unset means resolved's default, which is on
  resolvedMulticastDNSOn =
    resolvedMulticastDNS
    == null
    || lib.elem (lib.toLower (toString resolvedMulticastDNS)) ["yes" "true" "on" "1"];

  dnssdFile = {service, ...}: ''
    [Service]
    Name=${service.name}
    Type=${service.type}
    Port=${toString service.port}
    ${optionalString (service.txt != []) "TxtText=${concatStringsSep " " service.txt}"}
  '';

  isIPv6Enabled = config.networking.enableIPv6;
  optionalIPv6String = x: optionalString isIPv6Enabled x;

  tunnelServiceName = name: "${name}-tunnel";
  inherit (import ./nscd-utils.nix) nscdServiceName nscdDir;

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

  # glibc on NixOS loads NSS modules, such as systemd's for the users of
  # DynamicUser services, only in nscd. Confined services can't use the
  # host's nscd, which resolves names outside the VPN, so each namespace
  # runs its own. Like the host's, it's nsncd, which doesn't cache.
  nscdEnabled = config.services.nscd.enable;

  # The host's nsswitch.conf, except that host names are only looked up in
  # /etc/hosts, the namespace's own addresses and the VPN's DNS server.
  # resolve would ask systemd-resolved, and mdns the host's avahi, both of
  # which resolve outside the VPN.
  namespaceNsswitch = let
    db = name: concatStringsSep " " config.system.nssDatabases.${name};
  in
    pkgs.writeText "netns-nsswitch.conf" ''
      passwd:    ${db "passwd"}
      group:     ${db "group"}
      shadow:    ${db "shadow"}
      sudoers:   ${db "sudoers"}

      hosts:     files myhostname dns
      networks:  files

      ethers:    files
      services:  ${db "services"}
      protocols: files
      rpc:       files

      subuid:    ${db "subuid"}
      subgid:    ${db "subgid"}
    '';

  # Confined in the namespace like the services that use it (see
  # systemd.nix), so its lookups use the namespace's resolv.conf
  namespaceToNscdService = name: {
    description = "Name Service Cache Daemon (nsncd) for the ${name} network namespace";
    bindsTo = ["${name}.service"];
    after = ["${name}.service"];
    wantedBy = ["${name}.service"];

    vpnConfinement = {
      enable = true;
      vpnNamespace = name;
    };

    environment.LD_LIBRARY_PATH = config.system.nssModules.path;

    # Hardened like the host's nscd service
    serviceConfig = {
      ExecStart = "${pkgs.nsncd}/bin/nsncd";
      Type = "notify";
      User = config.services.nscd.user;
      Group = config.services.nscd.group;
      Environment = [
        "NSNCD_HANDOFF_TIMEOUT=10"
        "NSNCD_SOCKET_PATH=${nscdDir name}/socket"
      ];
      ReadWritePaths = [(nscdDir name)];
      BindReadOnlyPaths = ["${namespaceNsswitch}:/etc/nsswitch.conf"];
      RemoveIPC = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictSUIDSGID = true;
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      Restart = "always";
    };
  };
in {
  imports = [./systemd.nix ./vpntunnel-wrapper.nix] ++ [(mkRenamedOptionModule ["vpnnamespaces"] ["vpnNamespaces"])];

  options.vpnNamespaces = mkOption {
    type = attrsOf (submodule [(import ./options.nix)]);
    default = {};
  };

  config = mkIf (config.vpnNamespaces != {}) (mkMerge [
    {
      warnings = concatMap (ns: ns.warnings) (attrValues config.vpnNamespaces);

      boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
      boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = mkIf isIPv6Enabled 1;

      systemd.services =
        mapAttrs' (n: v: nameValuePair n (namespaceToService n v)) config.vpnNamespaces
        // mapAttrs' (n: v: nameValuePair (tunnelServiceName n) (namespaceToTunnelService n v)) config.vpnNamespaces;

      systemd.tmpfiles.rules = [
        # Make sure resolvconf path exists
        "d /run/resolvconf 0755 root root"

        # Confined services and vpntunnel hide the host's nscd, which
        # resolves names outside the VPN, by mounting over its directory,
        # either the namespace's nscd directory or an empty one. It must
        # exist for that also without nscd, as nscd may be enabled later.
        # The ":" prefixes leave an existing directory alone.
        "d /run/nscd :0755 :root :root -"
      ];
    }

    # systemd removes a runtime directory when its service stops, and the
    # kernel then removes the mounts on it in all mount namespaces. Confined
    # services and commands run with vpntunnel would see the host's nscd
    # after it restarts, so keep the directory.
    (mkIf config.services.nscd.enable {
      systemd.services.nscd.serviceConfig.RuntimeDirectoryPreserve = "yes";
    })

    (mkIf nscdEnabled {
      systemd.services = mapAttrs' (n: _: nameValuePair (nscdServiceName n) (namespaceToNscdService n)) config.vpnNamespaces;

      # Confined services bind this directory, so it exists while nsncd
      # doesn't run, and stays the same directory when nsncd restarts
      systemd.tmpfiles.rules =
        mapAttrsToList (n: _: "d ${nscdDir n} 0755 ${config.services.nscd.user} ${config.services.nscd.group} -")
        config.vpnNamespaces;
    })

    # Announce the namespaces' DNS-SD services from the host via
    # systemd-resolved, with the host's address and the mapped ports
    (mkIf (dnssdServices != []) {
      assertions =
        [
          {
            assertion = config.services.resolved.enable;
            message = "vpnNamespaces.*.dnssd announces services with systemd-resolved; enable services.resolved.";
          }
        ]
        ++ map (s: {
          assertion = dnssdPortIsMapped s;
          message = ''
            vpnNamespaces.${s.ns}.dnssd: "${s.service.name}" announces port ${toString s.service.port},
            which isn't the host side (`from`) of a ${dnssdProtocol s.service} mapping in
            vpnNamespaces.${s.ns}.portMappings, so clients couldn't reach it.
          '';
        })
        dnssdServices;

      warnings =
        optional (config.services.avahi.enable or false) ''
          vpnNamespaces.*.dnssd announces services with systemd-resolved's mDNS responder,
          but avahi is enabled too. Two mDNS responders on one host conflict; disable one.
        ''
        ++ optional (!resolvedMulticastDNSOn) ''
          vpnNamespaces.*.dnssd announces services with systemd-resolved's mDNS responder,
          but resolved's MulticastDNS is set to "${toString resolvedMulticastDNS}", so nothing
          is announced. Set it to "yes", or leave it unset.
        '';

      environment.etc = listToAttrs (map (s:
        nameValuePair "systemd/dnssd/${s.fileName}.dnssd" {text = dnssdFile s;})
      dnssdServices);

      networking.firewall.allowedUDPPorts = [5353];
    })
  ]);
}
