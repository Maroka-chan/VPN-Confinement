# Names for the nscd of each namespace (see vpn-netns.nix)
{
  nscdServiceName = name: "${name}-nscd";

  # Holds the socket. Confined services see it as /run/nscd, where glibc
  # looks for nscd.
  nscdDir = name: "/run/nscd-${name}";
}
