{
  outputs = inputs: {
    # vpntunnel, for adding it to your own package set
    overlays.default = final: prev: {
      vpntunnel = prev.callPackage ./pkgs/vpn-tunnel.nix {};
    };

    nixosModules = rec {
      vpnConfinement = ./modules/vpn-netns.nix;
      default = vpnConfinement;
    };
  };
}
