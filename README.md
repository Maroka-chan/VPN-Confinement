<div align="center">
  <h3>⛓️ VPN-Confinement ⛓️</h3>
  <p>A NixOS module that lets you route traffic from systemd services through a VPN while preventing DNS leaks.</p>
</div>

##

<br/>

> [!IMPORTANT]
> To "prevent" DNS leaks, this module simply makes the NSCD socket inaccessible to a systemd service. This might cause other problems, and leaks have only been tested when resolving DNS over UDP. Other ways of resolving DNS like DoT and DoH have not been tested, and DNS can leak in other ways, so you are always advised to monitor and test for DNS leaks yourself.

# Installation

## Nix Flake

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    vpn-confinement.url = "github:Maroka-chan/VPN-Confinement";
  };

  outputs = { self, nixpkgs, vpn-confinement, ... }:
  {
    # Change hostname, system, etc. as needed
    nixosConfigurations.hostname = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        vpn-confinement.nixosModules.default
      ];
    };
  };
}

```

# Usage

## Define VPN network namespace

```nix
vpnNamespaces.<name> = { # The name is limited to 7 characters
  enable = true;
  wireguardConfigFile = <path to secret wireguard config file>;
  allowedIngress = [
    "<ip or subnet>"
  ];
  allowedEgress = [ # Destinations the namespace may reach outside the tunnel
    "<ip or subnet>"
  ];
  portMappings = [
    <port> # Coerced to { from = <port>; to = <port>; protocol = "tcp"; }
    {
      from = <port on host>;
      to = <port in VPN network namespace>;
      protocol = "<transport protocol>"; # protocol = "tcp" (default), "udp", or "both"
    }
  ];
  vpn.allowedTCPPorts = [ <TCP ports to allow inbound on the VPN interface.> ];
  vpn.allowedUDPPorts = [ <UDP ports to allow inbound on the VPN interface.> ];
  dnssd = [ # Services to announce on the LAN over mDNS (see below)
    {
      name = "<instance name>"; # e.g. "My service on %H"
      type = "<service type>";  # e.g. "_http._tcp"
      port = <port on host>;    # The `from` side of a port mapping
      txt = [ "<key=value>" ];  # Optional
    }
  ];
};
```

## Announce services on the LAN (mDNS / DNS-SD)

Services in the namespace can't announce themselves on the LAN. With `dnssd`,
the host announces them instead, with its own address and the mapped port,
using systemd-resolved, which must be enabled.

```nix
services.resolved.enable = true;

vpnNamespaces.wg = {
  # ...
  portMappings = [ 9091 ];
  dnssd = [
    {
      name = "Transmission on %H";
      type = "_http._tcp";
      port = 9091;
      txt = [ "path=/transmission/web/" ];
    }
  ];
};
```

`port` must be the host side (`from`) of one of the namespace's `portMappings`,
as that is where clients on the LAN connect. `%H` in `name` is replaced with
the host name.

This enables mDNS in systemd-resolved and opens UDP port 5353. The services are
announced on every link where mDNS is enabled, which depends on what manages
the link:

- **NetworkManager:** every connection, unless it sets `connection.mdns`
  itself.
- **systemd-networkd:** no network, unless it enables mDNS. Enable it on your
  LAN network:
  ```nix
  systemd.network.networks."<lan network>".networkConfig.MulticastDNS = true;
  ```
- **NixOS's default scripted networking**, used when neither of the above is
  enabled: every link. Nothing configures mDNS on the link, so it follows
  resolved's global mDNS setting, which `dnssd` sets to on.

To stop announcing on a NetworkManager connection, such as public Wi-Fi, limit
its mDNS to looking up names, then reconnect:

```
nmcli connection modify "<connection>" connection.mdns resolve
```

Check the announcement from another machine on the LAN with
`avahi-browse --resolve --terminate _http._tcp`. Don't also enable avahi on
the host itself: avahi and systemd-resolved would both answer mDNS queries, and
their answers conflict.

## Add systemd service to VPN network namespace

```nix
systemd.services.<name>.vpnConfinement = {
  enable = true;
  vpnNamespace = "<network namespace name>";
};
```

## Example

```nix
# configuration.nix
{ pkgs, lib, config, ... }:
{
  # Define VPN network namespace
  vpnNamespaces.wg = {
    enable = true;
    wireguardConfigFile = /. + "/secrets/wg0.conf";
    allowedIngress = [
      "192.168.0.0/24"
    ];
    portMappings = [
      9091 # Coerced to { from = 9091; to = 9091; protocol = "tcp"; }
    ];
    vpn.allowedTCPPorts = [ 60729 ];
    vpn.allowedUDPPorts = [ 60729 ];
  };

  # Add systemd service to VPN network namespace
  systemd.services.transmission.vpnConfinement = {
    enable = true;
    vpnNamespace = "wg";
  };

  services.transmission = {
    enable = true;
    settings = {
      "rpc-bind-address" = "192.168.15.1"; # Bind RPC/WebUI to VPN network namespace address

      # RPC-whitelist examples
      "rpc-whitelist" = "192.168.15.5"; # Access from default network namespace
      "rpc-whitelist" = "192.168.1.*";  # Access from other machines on specific subnet
      "rpc-whitelist" = "127.0.0.1";    # Access through loopback within VPN network namespace
    };
  };
}
```

> [!NOTE]
> Access from the default network namespace is done using the VPN network namespace address.\
> `curl 192.168.15.1:9091`

See all options and their descriptions in the [module file](modules/options.nix).
