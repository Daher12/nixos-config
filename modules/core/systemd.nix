{ lib, ... }:

{
  systemd = {
    settings.Manager = {
      DefaultTimeoutStopSec = lib.mkDefault "30s";
      DefaultTimeoutStartSec = lib.mkDefault "90s";
    };
    # 26.11: user.extraConfig was replaced by typed settings attrs.
    user.settings.Manager.DefaultTimeoutStopSec = "10s";
    # Force-disable, fleet-wide: no core dumps on any host. Coupled: the
    # kernel.core_pattern replacement in core/sysctl.nix keys off this.
    coredump.enable = lib.mkForce false;
  };

  # Fleet journald policy: cap the journal on every host so a new host
  # can't inherit the upstream unbounded default, and keep the 26.05
  # Storage=persistent default (26.11 renders no Storage, and systemd's
  # own "auto" is volatile on a fresh install with no /var/log/journal).
  # mkDefault — hosts override wholesale (latitude "SystemMaxUse=100M";
  # nix-media's full persistent block). 26.11: extraConfig →
  # settings.Journal (unit-conf typed attrs).
  services.journald.settings.Journal = {
    Storage = lib.mkDefault "persistent";
    SystemMaxUse = lib.mkDefault "200M";
  };

  # Skip only the NixOS manual/options doc build (was documentation.enable,
  # which also took `man` down with it — man pages stay available now).
  documentation.nixos.enable = lib.mkDefault false;
}
