{lib}: let
  inherit (lib) deepSeq splitString toInt;
  inherit (builtins) length elemAt all tryEval;
in {
  isValidIPv4 = ip: let
    maskSplit = splitString "/" ip;
    maskSplitLen = length maskSplit;
    ipaddr = elemAt maskSplit 0;
    maskstr =
      if maskSplitLen > 1
      then elemAt maskSplit 1
      else null;
    octets = splitString "." ipaddr;
  in
    # Validate mask if present
    maskSplitLen
    <= 2
    && (
      maskstr
      == null
      || (
        let
          mask = tryEval (toInt maskstr);
        in
          maskstr
          != "-0"
          && mask.success
          && mask.value >= 0
          && mask.value <= 32
      )
    )
    # Ensure IP has exactly 4 octets (x.x.x.x)
    && (length octets) == 4
    # Ensure all octets are within the 8-bit range
    && all
    (
      octetstr: let
        octet = tryEval (toInt octetstr);
      in
        octetstr
        != "-0"
        && octet.success
        && octet.value >= 0
        && octet.value <= 255
    )
    octets;

  # nixpkgs' parser throws on anything that isn't an IPv6 address with an
  # optional prefix length of 1 to 128
  isValidIPv6 = ip: (tryEval (deepSeq (lib.network.ipv6.fromString ip) true)).success;
}
