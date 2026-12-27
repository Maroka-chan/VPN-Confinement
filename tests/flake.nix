{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    flake-parts.url = "github:hercules-ci/flake-parts";
    flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs";
  };

  outputs = inputs @ {flake-parts, ...}:
    flake-parts.lib.mkFlake {inherit inputs;} {
      systems = ["x86_64-linux"];
      perSystem = {pkgs, ...}: {
        checks.interfaces = pkgs.testers.runNixOSTest ./test.nix;
        checks.e2e = pkgs.testers.runNixOSTest ./e2e.nix;
        checks.dnssd = pkgs.testers.runNixOSTest ./dnssd.nix;
        checks.resolv = pkgs.testers.runNixOSTest ./resolv.nix;
        checks.ping-group-range = pkgs.testers.runNixOSTest ./ping-group-range.nix;
        checks.nspawn = pkgs.testers.runNixOSTest ./nspawn.nix;
        checks.vpntunnel-wrapper = pkgs.testers.runNixOSTest ./vpntunnel-wrapper.nix;
        checks.types = pkgs.callPackage ./types.nix {};
      };
    };
}
