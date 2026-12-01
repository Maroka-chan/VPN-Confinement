# Rule generators. Each returns a list of rules in iptables-restore format,
# without the table header and COMMIT, so the caller can apply a whole table
# or chain atomically.
{lib}: let
  inherit (lib) concatMap;

  protocolsOf = protocol:
    if protocol == "both"
    then ["tcp" "udp"]
    else [protocol];

  # Accept incoming connections on an interface, for a list of
  # { value = <port>; protocol = "tcp" | "udp" | "both"; }
  inputAcceptRules = interface: ports:
    concatMap (
      port:
        map (
          protocol: "-A INPUT -i ${interface} -p ${protocol} -m ${protocol} --dport ${toString port.value} -j ACCEPT"
        ) (protocolsOf port.protocol)
    )
    ports;
in {
  # Accept the `to` port of each port mapping on an interface
  portMapInputRules = interface: portMappings:
    inputAcceptRules interface (map (portMap: {
        value = portMap.to;
        inherit (portMap) protocol;
      })
      portMappings);

  # Accept a list of ports of a single protocol on an interface
  allowedPortInputRules = interface: ports: protocol:
    inputAcceptRules interface (map (value: {inherit value protocol;}) ports);

  # DNAT the `from` port of each port mapping to the `to` port of an address.
  # IPv6 addresses must be passed in brackets.
  dnatRules = chain: address: portMappings:
    concatMap (
      portMap:
        map (
          protocol: "-A ${chain} -p ${protocol} -m ${protocol} --dport ${toString portMap.from} -j DNAT --to-destination ${address}:${toString portMap.to}"
        ) (protocolsOf portMap.protocol)
    )
    portMappings;
}
