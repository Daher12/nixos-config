{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:

let
  cfg = config.features.secureboot;
in
{
  imports = [ inputs.lanzaboote.nixosModules.lanzaboote ];

  options.features.secureboot = {
    enable = lib.mkEnableOption "Lanzaboote Secure Boot support";

    pkiBundle = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/sbctl";
      description = "Path to the sbctl PKI bundle holding the UEFI secure-boot keys";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ pkgs.sbctl ];

    # Plain false, no mkForce: core/boot.nix already mkDefaults this off
    # whenever secure boot is active — a force would silently swallow a
    # genuine future conflict (audit 2026-11-18).
    boot.loader.systemd-boot.enable = false;

    boot.lanzaboote = {
      enable = true;
      inherit (cfg) pkiBundle;
    };

    environment.persistence = lib.mkIf config.features.impermanence.enable {
      # Holds the UEFI signing keys. Impermanence applies `mode` only when it
      # creates the directory — existing hosts need a one-time chmod 700.
      "/persist/system".directories = [
        {
          directory = cfg.pkiBundle;
          mode = "0700";
        }
      ];
    };
  };
}
