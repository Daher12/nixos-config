{ lib, ... }:

{
  systemd = {
    settings.Manager = {
      DefaultTimeoutStopSec = lib.mkDefault "30s";
      DefaultTimeoutStartSec = lib.mkDefault "90s";
    };
    # 26.11 NOTE: user.extraConfig is removed there in favor of
    # systemd.user.settings.Manager — which this 26.05 pin does not have
    # yet. Migrate in the 26.11 update session.
    user.extraConfig = ''
      DefaultTimeoutStopSec=10s
    '';
    # Force-disable: no core dumps on desktop/laptop, no docs rebuild overhead
    coredump.enable = lib.mkForce false;
  };

  # Fleet journald policy: cap the journal on every host so a new host
  # can't inherit the upstream unbounded default. mkDefault — hosts
  # override wholesale (latitude "SystemMaxUse=100M"; nix-media's full
  # persistent block). 26.11 NOTE: extraConfig is removed there in favor
  # of services.journald.settings.Journal — migrate this AND the
  # latitude/nix-media overrides in the 26.11 update session.
  services.journald.extraConfig = lib.mkDefault "SystemMaxUse=200M";

  # Skip only the NixOS manual/options doc build (was documentation.enable,
  # which also took `man` down with it — man pages stay available now).
  documentation.nixos.enable = lib.mkDefault false;
}
