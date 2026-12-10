{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.hardware.ryzen-tdp;
  toMW = watts: toString (watts * 1000);
in
{
  options.hardware.ryzen-tdp = {
    enable = lib.mkEnableOption "Ryzen TDP control via ryzenadj (AC/Battery profiles)";

    # Rembrandt note (2026-11-25): --stapm-limit is accepted but does not
    # stick on this SoC. Upstream's support matrix marks it "no effect", and
    # the on-device check agrees — the `ryzenadj --info` table logged by the
    # service still shows STAPM LIMIT 59.967 W right after a 50 W write, while
    # fast/slow/Tctl read back exactly as set. The knobs that take effect are
    # SLOW (sustained), FAST (burst) and Tctl. The stapm options are kept for
    # portability and are still written (harmless); the log lines name the
    # effective caps.
    #
    # On AC the firmware's skin-temperature policy governs sustained power
    # anyway (measured ~26-29 W with slow limits of 40/50/54 W alike), so the
    # configured slow limit only binds on battery, where it sits below that.
    ac = {
      stapm = lib.mkOption {
        type = lib.types.int;
        default = 54;
        description = "AC STAPM limit in watts (inert on Rembrandt; the slow limit is the real sustained cap)";
      };
      fast = lib.mkOption {
        type = lib.types.int;
        default = 60;
        description = "AC FAST limit in watts (short boost)";
      };
      slow = lib.mkOption {
        type = lib.types.int;
        default = 54;
        description = "AC SLOW limit in watts (long boost)";
      };
      temp = lib.mkOption {
        type = lib.types.int;
        default = 95;
        description = "AC Tctl temperature limit in °C";
      };
    };

    battery = {
      stapm = lib.mkOption {
        type = lib.types.int;
        default = 25;
        description = "Battery STAPM limit in watts (inert on Rembrandt; the slow limit is the real sustained cap)";
      };
      fast = lib.mkOption {
        type = lib.types.int;
        default = 30;
        description = "Battery FAST limit in watts (short boost)";
      };
      slow = lib.mkOption {
        type = lib.types.int;
        default = 25;
        description = "Battery SLOW limit in watts (long boost)";
      };
      temp = lib.mkOption {
        type = lib.types.int;
        default = 85;
        description = "Battery Tctl temperature limit in °C";
      };
    };

    watchdogInterval = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = "How often to re-apply limits";
    };

    settleDelaySec = lib.mkOption {
      type = lib.types.int;
      default = 2;
      description = "Delay before applying limits after wake";
    };
  };

  config = lib.mkIf cfg.enable (
    let
      setTdp = pkgs.writeShellApplication {
        name = "set-ryzen-tdp";
        runtimeInputs = [
          pkgs.is-on-ac
          pkgs.ryzenadj
        ];
        text = ''
          # No locking: systemd serializes a oneshot unit, and a re-trigger
          # arrives as restart (stop + fresh start).
          apply_limits() {
            if is-on-ac; then
              echo "Power: AC — caps fast ${toString cfg.ac.fast}W / slow ${toString cfg.ac.slow}W (sustained), Tctl ${toString cfg.ac.temp}C (stapm write inert on Rembrandt)"
              ryzenadj \
                --stapm-limit=${toMW cfg.ac.stapm} \
                --fast-limit=${toMW cfg.ac.fast} \
                --slow-limit=${toMW cfg.ac.slow} \
                --tctl-temp=${toString cfg.ac.temp}
            else
              echo "Power: Battery — caps fast ${toString cfg.battery.fast}W / slow ${toString cfg.battery.slow}W (sustained), Tctl ${toString cfg.battery.temp}C (stapm write inert on Rembrandt)"
              ryzenadj \
                --stapm-limit=${toMW cfg.battery.stapm} \
                --fast-limit=${toMW cfg.battery.fast} \
                --slow-limit=${toMW cfg.battery.slow} \
                --tctl-temp=${toString cfg.battery.temp}
            fi
            # Applied-limit ground truth into the journal (SMU fw version,
            # power metrics) — makes watchdog runs auditable against drift.
            ryzenadj --info || true
          }

          apply_limits
        '';
      };
    in
    {
      environment.systemPackages = [ pkgs.ryzenadj ];

      # ryzenadj's --info table (and every SMU register write) needs the
      # out-of-tree ryzen_smu driver — moved here from hosts/yoga so the
      # module is self-contained (it is the driver's only consumer).
      boot.kernelModules = [ "ryzen_smu" ];
      # nixpkgs pins ryzen-smu at 2025-10-22, which predates the mainline x86
      # cpuid API split in kernel 7.2 (the declarations moved out of the old
      # include chain into asm/cpuid/api.h), so the module fails to build on
      # any 7.2-based kernel — zen tracks 7.2 now too. Pin upstream's own fix
      # (d298366, "Fix cpuid include on 7.2+ kernels", 2026-08-15);
      # TODO(nixpkgs): drop this override once nixpkgs moves past it.
      boot.extraModulePackages = [
        (config.boot.kernelPackages."ryzen-smu".overrideAttrs (_: {
          version = "0.1.7-unstable-2026-08-15";
          src = pkgs.fetchFromGitHub {
            owner = "amkillam";
            repo = "ryzen_smu";
            rev = "d2983668300dd2a598e5a7dc40e71ce0678cc270";
            hash = "sha256-OmEoycRO3hGkqueLa0i6AzmwMEbdkkPrwJkMyYxOTek=";
          };
        }))
      ];

      systemd.services.ryzen-tdp-control = {
        description = "Apply Ryzen TDP limits (AC/Battery)";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-logind.service" ];

        unitConfig = {
          # Rate limiting disabled: plug/unplug transitions emit several
          # power_supply events in quick succession and each restart costs
          # settleDelaySec — the default 5-per-10s burst limit could drop
          # the final state for up to a watchdog interval after an AC flip.
          StartLimitBurst = 0;
          StartLimitIntervalSec = 0;
          # Machines whose power supplies expose no `online` attr (some
          # desktops/VMs) skip the unit entirely: without AC detection
          # neither profile is trustworthy, so firmware defaults stand.
          ConditionPathExistsGlob = "/sys/class/power_supply/*/online";
        };

        serviceConfig = {
          Type = "oneshot";
          ExecStartPre = "${pkgs.coreutils}/bin/sleep ${toString cfg.settleDelaySec}";
          ExecStart = lib.getExe setTdp;
          TimeoutStartSec = "10s";
        };
      };

      systemd.timers.ryzen-tdp-watchdog = {
        description = "Re-apply Ryzen TDP limits periodically";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = cfg.watchdogInterval;
          RandomizedDelaySec = "30s";
          Unit = "ryzen-tdp-control.service";
        };
      };

      # SYSTEMD_WANTS is only acted on when the device unit first becomes
      # active (systemd.device(5)); power supplies are active from boot, so
      # later `change` uevents never re-trigger a Wants — drive restarts via
      # RUN+ instead. restart (not start): a trigger landing while a run is
      # still in flight gets a fresh, post-change application.
      services.udev.extraRules = ''
        SUBSYSTEM=="power_supply", ACTION=="change", ATTR{online}=="?*", RUN+="${config.systemd.package}/bin/systemctl --no-block restart ryzen-tdp-control.service"
      '';

      # Re-apply after resume. post-resume.target was removed in NixOS 26.05
      # (rl-2605); resumeCommands now rides the `sleep-actions` unit, whose
      # stop right after resume is where NixOS runs resume hooks.
      powerManagement.resumeCommands = ''
        ${config.systemd.package}/bin/systemctl --no-block restart ryzen-tdp-control.service
      '';
    }
  );
}
