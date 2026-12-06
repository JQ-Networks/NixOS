# The host firewall: one nftables `inet filter` table with a default-drop
# input and forward chain. Other modules add to it through these options or
# by appending rules to jq-networks.supplemental.nftables.config.filter.
{ config, pkgs, lib, ... }:
with lib;
let
  cfg = config.jq-networks.services.firewall2;
  ts = cfg.tailscale;
  isV6 = p: lib.hasInfix ":" p;
  tsV4 = filter (p: !isV6 p) ts.prefixes;
  tsV6 = filter isV6 ts.prefixes;
  # tailscaled's own anti-spoof rule, but only for the tailnet's real prefixes.
  # tailscaled hardcodes 100.64.0.0/10, which also covers our own overlay
  # (100.64.101.x on lo, 100.64.102.x on tinc) and silently drops it.
  tsAntiSpoof = optionals ts.enable [
    {
      iifname = "!= ${ts.interface}";
      "ip saddr" = tsV4;
      counter = true;
      action = "drop";
      comment = "tailnet source on non-tailscale interface";
    }
    {
      iifname = "!= ${ts.interface}";
      "ip6 saddr" = tsV6;
      counter = true;
      action = "drop";
      comment = "tailnet source on non-tailscale interface";
    }
  ];

  # A port, or a range such as "18061-19050".
  ports = description: mkOption {
    inherit description;
    type = with types; listOf (either port str);
    default = [ ];
  };
  interfaces = description: mkOption {
    inherit description;
    type = with types; listOf str;
    default = [ ];
    example = [ "t-*" ];
  };
in
{
  options.jq-networks.services.firewall2 = {
    enable = mkEnableOption "the nftables host firewall";
    tcpOpenPorts = ports "TCP ports open to everyone on input.";
    udpOpenPorts = ports "UDP ports open to everyone on input.";
    trustedInterfaces = interfaces ''
      Fully trusted interfaces: everything arriving on them is accepted, both
      for this host (input) and for forwarding.
    '';
    forwardInterfaces = interfaces ''
      Interfaces whose traffic may be forwarded (routed through this host to
      anywhere). Input from them still goes through the input chain.
    '';
    mssClampInterfaces = interfaces ''
      Clamp the MSS of TCP SYNs forwarded out of these interfaces to the route
      MTU (PPPoE and other reduced-MTU uplinks).
    '';
    tailscale = {
      enable = mkEnableOption ''
        owning tailscale's netfilter rules here. tailscaled is switched to
        --netfilter-mode=off and its rules are reproduced in this table, with the
        anti-spoof drop narrowed to `prefixes` instead of all of 100.64.0.0/10
      '';
      interface = mkOption {
        type = types.str;
        default = config.services.tailscale.interfaceName;
        description = "Tailscale interface.";
      };
      port = mkOption {
        type = types.port;
        default = config.services.tailscale.port;
        description = "tailscaled's WireGuard UDP port, opened for direct peer connections.";
      };
      prefixes = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "100.68.0.0/16" "fd7a:115c:a1e0:2333::/64" ];
        description = "Tailnet address ranges (the control server's IP prefixes). Packets from these are only accepted on `interface`.";
      };
    };
  };
  config.services.tailscale.extraSetFlags = mkIf (cfg.enable && ts.enable) [ "--netfilter-mode=off" ];
  config.systemd.services.reload-podman-firewall = mkIf (config.virtualisation.podman.enable && cfg.enable) {
    description = "nftables firewall";
    after = [ "nftables.service" ];
    bindsTo = [ "nftables.service" ]; # Only starts if nftables exits with success
    wantedBy = [ "nftables.service" ]; # Creates a Wants dependency in service1
    partOf = [ "nftables.service" ]; # Propagates restart from nftables
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.podman}/bin/podman network reload --all";
    };
  };
  config.assertions = mkIf cfg.enable [
    {
      assertion = !ts.enable || ts.prefixes != [ ];
      message = "firewall2.tailscale.prefixes must list the tailnet's prefixes.";
    }
  ];
  config.jq-networks.supplemental.nftables =
    mkIf cfg.enable {
      enable = true;
      config = {
        filter = {
          family = "inet";
          sets = {
            allow_tcp = {
              type = "inet_service";
              flags = "interval";
              elements = cfg.tcpOpenPorts;
            };
            allow_udp = {
              type = "inet_service";
              flags = "interval";
              elements = cfg.udpOpenPorts;
            };
          };
          chains = {
            # replacement of iptables table Filter chain OUTPUT
            output = {
              type = "filter";
              hook = "output";
              priority = "100";
              policy = "accept";
              rules = [ ];
            };

            # replacement of iptables table Filter chain INPUT
            input = {
              type = "filter";
              hook = "input";
              priority = "filter";
              policy = "drop";
              rules = [
                {
                  iifname = "lo";
                  action = "accept";
                }
              ] ++ tsAntiSpoof ++ [
                {
                  iifname = cfg.trustedInterfaces;
                  action = "accept";
                  comment = "trusted interfaces";
                }
                {
                  "udp dport" = if ts.enable then ts.port else null;
                  action = "accept";
                  comment = "tailscale direct connections";
                }
                {
                  "ip protocol" = "icmp";
                  "icmp type" = "echo-request";
                  action = "accept";
                }
                {
                  "ip6 nexthdr" = "icmpv6";
                  action = "accept";
                }
                {
                  "ct state" = [ "related" "established" ];
                  counter = true;
                  action = "accept";
                }
                {
                  "tcp dport" = "@allow_tcp";
                  action = "accept";
                }
                {
                  "udp dport" = "@allow_udp";
                  action = "accept";
                }
              ];
            };

            # replacement of iptables table Filter chain FORWARD
            forward = {
              type = "filter";
              hook = "forward";
              priority = "filter";
              policy = "drop";
              rules = [
                {
                  oifname = cfg.mssClampInterfaces;
                  "tcp flags" = "syn";
                  "tcp option" = "maxseg size";
                  action = "set rt mtu";
                }
              ] ++ tsAntiSpoof ++ [
                {
                  iifname = cfg.trustedInterfaces ++ cfg.forwardInterfaces;
                  action = "accept";
                  comment = "forwarding from trusted and forward interfaces";
                }
                {
                  "ct state" = [ "related" "established" ];
                  counter = true;
                  action = "accept";
                  comment = "Allow established connections";
                }
              ];
            };
          };
        };
      };
    };
}
