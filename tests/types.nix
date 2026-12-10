# Checks the IP address validators behind the module's option types. Runs
# at evaluation time, without a VM.
{
  lib,
  runCommand,
}: let
  inherit (import ../lib/utils.nix {inherit lib;}) isValidIPv4 isValidIPv6;

  # Turns { "<input>" = <expected>; } into lib.runTests cases
  cases = name: check: expected:
    lib.mapAttrs' (input: valid:
      lib.nameValuePair "test ${name} '${input}'" {
        expr = check input;
        expected = valid;
      })
    expected;

  failures = lib.runTests (
    cases "isValidIPv6" isValidIPv6 {
      "::" = true;
      "::1" = true;
      "fd93::1" = true;
      "FD93::1" = true;
      "fd93:9701:1d00::1/64" = true;
      "1:2:3:4:5:6:7:8" = true;
      "1:2:3:4:5:6:7::" = true;
      "::2:3:4:5:6:7:8" = true;
      "::/1" = true;
      "::/128" = true;
      "::/0" = false;
      "::/129" = false;
      "fd93::1/" = false;
      "fd93::1/x" = false;
      "1::2::3" = false;
      ":1:" = false;
      "1:2:3:4:5:6:7" = false;
      "1:2:3:4:5:6:7:8:9" = false;
      "fd93::g" = false;
      "fd93::12345" = false;
      "fe80::1%eth0" = false;
      "1.2.3.4" = false;
      "" = false;
    }
    // cases "isValidIPv4" isValidIPv4 {
      "1.2.3.4" = true;
      "10.0.0.0/8" = true;
      "0.0.0.0/0" = true;
      "1.2.3.4/33" = false;
      "1.2.3.256" = false;
      "1.2.3" = false;
      "::1" = false;
      "" = false;
    }
  );
in
  runCommand "types-test" {} (
    if failures == []
    then "touch $out"
    else throw "IP validator tests failed:\n${lib.generators.toPretty {} failures}"
  )
