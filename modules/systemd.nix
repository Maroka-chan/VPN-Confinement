{
  lib,
  config,
  ...
}: let
  inherit
    (lib)
    mkOption
    mkRenamedOptionModule
    mkIf
    mkMerge
    optional
    optionals
    concatMap
    attrValues
    getAttrFromPath
    showOption
    showFiles
    ;
  inherit
    (lib.types)
    attrsOf
    submodule
    bool
    str
    listOf
    ;

  # With systemd-resolved, /etc/resolv.conf is a symlink into this directory,
  # whose files resolved replaces (writes a new file and renames it over the
  # old one) whenever DNS settings change. A bind mount onto such a file stays
  # on the replaced file, so confined services would silently fall back to the
  # host's resolver, which isn't reachable from the namespace. Instead they
  # get their own empty directory there, holding the namespace's resolv.conf.
  # That also hides resolved's socket, so lookups can't go around the VPN.
  #
  # Confined services get that directory whether resolved is enabled or not,
  # so it stays hidden from running services when resolved is started later,
  # without having to restart them.
  resolvedDir = "/run/systemd/resolve";

  inherit (import ./nscd-utils.nix) nscdServiceName nscdDir;

  # The system's configuration. Inside each service's settings below,
  # `config` is the service's own configuration instead.
  systemConfig = config;

  # Renamed options of each systemd service, as paths within the service
  renamedOptions = [
    {
      from = ["vpnconfinement" "enable"];
      to = ["vpnConfinement" "enable"];
    }
    {
      from = ["vpnconfinement" "vpnnamespace"];
      to = ["vpnConfinement" "vpnNamespace"];
    }
  ];
in {
  options.systemd.services = mkOption {
    type = attrsOf (
      submodule (
        {
          config,
          options,
          name,
          ...
        }: {
          options.vpnConfinement = {
            enable = mkOption {
              type = bool;
              default = false;
              description = ''
                Whether to confine the systemd service in a
                networking namespace which routes traffic through a
                VPN tunnel and forces a specified DNS.
              '';
            };
            vpnNamespace = mkOption {
              type = str;
              default = null;
              example = "wg";
              description = ''
                Name of the VPN networking namespace to
                use for the systemd service.
              '';
            };

            # Collected into the top-level `warnings` below
            warnings = mkOption {
              type = listOf str;
              default = [];
              internal = true;
              visible = false;
            };
          };

          # mkRenamedOptionModule keeps the old names working, but it only
          # prints its warning in a submodule that declares an option called
          # `warnings`. Declaring that here would add it to every systemd
          # service, and evaluation fails if another module declares it too.
          # So the warning is built below in vpnConfinement.warnings, which
          # only this module declares.
          imports = map (rename: mkRenamedOptionModule rename.from rename.to) renamedOptions;

          config = mkMerge [
            {
              vpnConfinement.warnings = concatMap (rename: let
                old = getAttrFromPath rename.from options;
                new = getAttrFromPath rename.to options;
              in
                # Same message as mkRenamedOptionModule, with full option paths
                optional old.isDefined
                "The option `${showOption old.loc}' defined in ${showFiles old.files} has been renamed to `${showOption new.loc}'.")
              renamedOptions;
            }

            (let
              vpn = config.vpnConfinement.vpnNamespace;
              namespace = systemConfig.vpnNamespaces.${vpn} or null;

              # Whether the service gets the namespace's nscd as /run/nscd.
              # The host's stays hidden from the namespace's nscd itself, and
              # from all confined services when nscd is disabled.
              useNamespaceNscd = systemConfig.services.nscd.enable && name != nscdServiceName vpn;
            in
              mkIf config.vpnConfinement.enable {
                bindsTo = ["${vpn}.service"];
                after = ["${vpn}.service"] ++ optional useNamespaceNscd "${nscdServiceName vpn}.service";
                wants = optional useNamespaceNscd "${nscdServiceName vpn}.service";

                # A configuration change reloads the namespace, so confined
                # services keep running. A service bound to the namespace's
                # old address would stop working though, so restart them when
                # it changes.
                restartTriggers = optionals (namespace != null) [
                  namespace.namespaceAddress
                  namespace.namespaceAddressIPv6
                ];

                serviceConfig = {
                  NetworkNamespacePath = "/run/netns/${vpn}";

                  InaccessiblePaths =
                    optional (!useNamespaceNscd) "/run/nscd"
                    ++ ["/run/resolvconf"];

                  TemporaryFileSystem = ["${resolvedDir}:ro"];

                  # /etc/resolv.conf, and both names it points to with resolved
                  # (stub or uplink mode)
                  BindReadOnlyPaths =
                    map (path: "/etc/netns/${vpn}/resolv.conf:${path}:norbind")
                    ["/etc/resolv.conf" "${resolvedDir}/stub-resolv.conf" "${resolvedDir}/resolv.conf"]
                    ++ optional useNamespaceNscd "${nscdDir vpn}:/run/nscd";
                };
              })
          ];
        }
      )
    );
  };

  config.warnings = concatMap (service: service.vpnConfinement.warnings) (attrValues config.systemd.services);
}
