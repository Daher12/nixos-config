{ config, lib, ... }:

let
  cfg = config.features.power-tlp;
in
{
  options.features.power-tlp = {
    enable = lib.mkEnableOption "TLP power management";

    # TLP's power-profiles-daemon-compatible D-Bus interface (tlp-pd): makes
    # the three TLP 1.9+ profiles (performance / balanced / power-saver)
    # switchable from the desktop via the standard
    # org.freedesktop.UPower.PowerProfiles API, and queryable with
    # `tlp-stat -m`. Classic AC/battery auto-switching keeps working on top.
    # Asserted against power-profiles-daemon by the upstream module — which
    # this module force-disables below.
    pd = {
      enable = lib.mkEnableOption "TLP's tlp-pd D-Bus profile interface";
    };

    settings = lib.mkOption {
      # Same value types as upstream services.tlp.settings. Typed so
      # conflicting definitions fail at eval time — plain attrs merges
      # silently and quietly keeps the last value.
      type = lib.types.attrsOf (
        lib.types.oneOf [
          lib.types.bool
          lib.types.int
          lib.types.float
          lib.types.str
          (lib.types.listOf lib.types.str)
        ]
      );
      default = { };
      description = "TLP configuration settings";
    };
  };

  config = lib.mkIf cfg.enable {
    # Plain false: any host-level `true` conflicts loudly at eval time.
    # (The old mutual-exclusion assertion was dead — it read the fixed
    # point AFTER this assignment, so it could never fire — removed
    # 2026-11-18 audit.)
    services.power-profiles-daemon.enable = false;

    services.tlp = {
      enable = true;
      pd.enable = cfg.pd.enable;
      settings = lib.mkMerge [
        {
          # powersave (TLP's own default), NOT schedutil: under amd/intel_pstate
          # in active mode the only valid governors are performance/powersave —
          # schedutil gets rejected. TLP then drives behavior via EPP, not the
          # governor. Both fleet laptops run pstate active.
          CPU_SCALING_GOVERNOR_ON_AC = lib.mkDefault "powersave";
          CPU_SCALING_GOVERNOR_ON_BAT = lib.mkDefault "powersave";
          # USB_AUTOSUSPEND / USB_EXCLUDE_AUDIO dropped 2026-12-10: 1 is
          # TLP's own default for both (tlp.conf in the 1.9.1 store package)
          # — pinning a default only keeps it from moving upstream.
        }
        cfg.settings
      ];
    };
  };
}
