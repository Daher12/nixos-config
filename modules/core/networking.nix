{ config, lib, ... }:

let
  cfg = config.core.networking;
in
{
  options.core.networking = {
    backend = lib.mkOption {
      type = lib.types.enum [
        "iwd"
        "wpa_supplicant"
      ];
      default = "iwd";
      description = "WiFi backend for NetworkManager";
    };
    dns = lib.mkOption {
      type = lib.types.enum [
        "systemd-resolved"
        "none"
      ];
      default = "systemd-resolved";
      description = "DNS resolver backend";
    };
  };

  config = {
    networking.networkmanager = {
      enable = lib.mkDefault true;
      wifi.backend = cfg.backend;
      inherit (cfg) dns;
    };

    services.resolved = lib.mkIf (cfg.dns == "systemd-resolved") {
      enable = true;
      # Only the non-default here: DNSStubListener/Cache/DNSOverTLS equal
      # the systemd + NixOS defaults (yes/yes/no) — restating them just
      # rots. CacheFromLocalhost IS a deviation (default: no).
      settings.Resolve.CacheFromLocalhost = "yes";
    };

    # Laptop-only concern in practice: nix-media disables NetworkManager
    # (systemd-networkd + its own wait-online serve network-online.target
    # there, e.g. for ntfy). Gated on NetworkManager itself: an ungated
    # definition — including a leaf-level `wantedBy = lib.mkIf …`, which
    # still instantiates the unit submodule — emits a stub unit file for a
    # service that does not exist on the server (verified 2026-12-19 by eval).
    systemd.services.NetworkManager-wait-online = lib.mkIf config.networking.networkmanager.enable {
      wantedBy = lib.mkForce [ ];
    };
  };
}
