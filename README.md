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

systemd-resolved announces the services on every link where mDNS is enabled.
By default, that's every link, except systemd-networkd networks that don't
enable it. To announce on such a network, enable it there:

```nix
systemd.network.networks."<lan network>".networkConfig.MulticastDNS = true;
```

`dnssd` also opens UDP port 5353 in the firewall on all interfaces, so
resolved can answer queries for the services. If resolved's `MulticastDNS` is
set to anything but `yes`, nothing is announced, and the module warns about it.

To keep a NetworkManager connection, such as public Wi-Fi, from announcing and
answering, limit its mDNS to looking up names, then reconnect:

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

## Run any program in a VPN network namespace

`vpntunnel` runs a program in a VPN network namespace, with the same DNS leak protection as confined systemd services. Unlike `ip netns exec`, it hides the host's DNS services from the program, and normal users can run it without root.

```nix
# configuration.nix

vpnNamespaces.<name> = { ... };
programs.vpntunnel.enable = true;
```

```bash
vpntunnel <name> <command> [args...]

# Example
vpntunnel wg firefox
```

> [!IMPORTANT]
> Be cautious when wrapping a program that already has an instance running.
> For example, browsers such as Firefox will use the existing instance and simply open a new window. This means the new window is still running on the host and not inside the VPN network namespace!

## Startup without internet access

Each namespace is managed by two systemd services:

- `<name>.service` sets up the network namespace, its interfaces and the kill switch. It doesn't need network access, so confined services start right away.
- `<name>-tunnel.service` configures WireGuard inside the namespace. If an `Endpoint` hostname can't be resolved yet, it keeps retrying in the background until it can.

Until the tunnel is configured, and whenever the VPN server can't be reached, confined services have no internet access. Traffic never bypasses the tunnel. Once the endpoint is reachable, WireGuard connects without restarting anything.

> [!NOTE]
> WireGuard only connects when the namespace sends traffic. If a service only accepts incoming connections through the VPN, for example through a port forward from your VPN provider, add `PersistentKeepalive = 25` to the `[Peer]` section of your WireGuard config.

Check the tunnel with `systemctl status <name>-tunnel` and `sudo ip netns exec <name> wg show`.

## Testing for DNS leaks

The note above advises testing for DNS leaks yourself. Two quick ways to do it, with `wg` standing for your namespace name:

```bash
# Ask the resolver that actually reached the authoritative servers to identify itself.
# The address printed should belong to your VPN provider, not to your ISP or your LAN.
vpntunnel wg dig +short TXT whoami.ds.akahelp.net
vpntunnel wg dig +short TXT o-o.myaddr.l.google.com

# Repeat over TCP, which takes a different path from UDP lookups
vpntunnel wg dig +tcp +short TXT whoami.ds.akahelp.net
```

Run the same commands without `vpntunnel` to see what the host uses: the two results should differ.

For applications that resolve names themselves (browsers with DNS over HTTPS, for example), start a separate browser instance inside the namespace, as explained above, with its own profile, such as `vpntunnel wg firefox --no-remote --profile /tmp/vpn-test`, then open a browser-based test such as [dnsleaktest.com](https://www.dnsleaktest.com) or the [AnonymFlow DNS leak test](https://www.anonymflow.com/en/tools/dns-leak-test), which names each resolver that answered and flags any outside the VPN exit country.

## Changing the configuration

When a namespace's options change, `nixos-rebuild switch` reloads `<name>.service` instead of restarting it. The existing namespace is reconfigured in place, and confined services keep running in it. The firewall is replaced in a single step, so the kill switch stays in place throughout. Only changing `namespaceAddress` or `namespaceAddressIPv6` also restarts the confined services, as a service bound to the old address would stop working.

`nixos-rebuild switch` doesn't apply changes to the WireGuard config file. After editing it, apply its `Address` and `DNS` settings with `systemctl reload <name>`, and its peers with `systemctl restart <name>-tunnel`. A changed `Address` breaks connections using the old address, so restart the affected confined services yourself.

Stopping or restarting `<name>.service` removes the namespace, which also stops the confined services.
