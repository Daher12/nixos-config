{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.hardware.ryzen-tdp;
  toMW = watts: toString (watts * 1000);
  wattsType = lib.types.ints.between 5 120;
  tempType = lib.types.ints.between 60 100;

  # One option per knob, instantiated for AC and battery so the two profiles
  # cannot drift apart — only their defaults differ.
  mkProfile =
    prefix: defaults:
    builtins.listToAttrs (
      map
        (
          knob:
          lib.nameValuePair knob.name (
            lib.mkOption {
              inherit (knob) type;
              default = defaults.${knob.name};
              description = "${prefix} ${knob.description}";
            }
          )
        )
        [
          {
            name = "stapm";
            type = wattsType;
            description = "STAPM limit in watts (inert on Rembrandt; the slow limit is the real sustained cap)";
          }
          {
            name = "fast";
            type = wattsType;
            description = "FAST limit in watts (short boost)";
          }
          {
            name = "slow";
            type = wattsType;
            description = "SLOW limit in watts (long boost)";
          }
          {
            name = "temp";
            type = tempType;
            description = "Tctl temperature limit in °C";
          }
        ]
    );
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
    # Same on battery: STAPM LIMIT reads back 25 W after a 15 W write
    # (journal 2026-12-18 22:12).
    ac = mkProfile "AC" {
      stapm = 54;
      fast = 60;
      slow = 54;
      temp = 95;
    };

    battery = mkProfile "Battery" {
      stapm = 25;
      fast = 30;
      slow = 25;
      temp = 85;
    };

    watchdogInterval = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = "How often to re-apply limits";
    };

    settleDelaySec = lib.mkOption {
      type = lib.types.ints.between 0 60;
      default = 2;
      description = "Seconds to wait before every application — boot, power-supply change, wake and watchdog ticks alike";
    };
  };

  config = lib.mkIf cfg.enable (
    let
      setTdp = pkgs.writeShellApplication {
        name = "set-ryzen-tdp";
        runtimeInputs = [
          pkgs.is-on-ac
          pkgs.ryzenadj
          pkgs.gnugrep
        ];
        text = ''
          # No locking: systemd serializes a oneshot unit, and a re-trigger
          # arrives as restart (stop + fresh start).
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
          # Applied-limit ground truth into the journal — makes watchdog runs
          # auditable against drift. LIMIT rows only: the full --info table was 28
          # of ~39 lines per run (33.9k rows in 24 days); `sudo ryzenadj --info`
          # prints it on demand. The first run after a resume can read a stale PM
          # table and log garbage in these rows too (journal 2026-12-18 22:12:11) —
          # the next run is authoritative. `|| true` is required:
          # writeShellApplication runs with pipefail, so an empty grep fails the unit.
          ryzenadj --info | grep -E '^\| (STAPM|PPT|THM) LIMIT' || true
        '';
      };
    in
    {
      assertions = [
        {
          assertion = cfg.ac.fast >= cfg.ac.slow;
          message = "ryzen-tdp: ac.fast (${toString cfg.ac.fast} W) must be >= ac.slow (${toString cfg.ac.slow} W)";
        }
        {
          assertion = cfg.battery.fast >= cfg.battery.slow;
          message = "ryzen-tdp: battery.fast (${toString cfg.battery.fast} W) must be >= battery.slow (${toString cfg.battery.slow} W)";
        }
      ];

      environment.systemPackages = [ pkgs.ryzenadj ];

      # ryzenadj's --info table (and every SMU register write) needs the
      # out-of-tree ryzen_smu driver — moved here from hosts/yoga so the
      # module is self-contained (it is the driver's only consumer).
      boot.kernelModules = [ "ryzen_smu" ];
      # nixpkgs stock ryzen-smu reached 0.1.7-unstable-2026-08-15 (d298366,
      # the kernel-7.2 cpuid fix) by the 26.11 pin — the former overrideAttrs
      # pin evaluated to the identical drvPath, so the stock package is now
      # referenced directly (2026-12-10 sweep).
      boot.extraModulePackages = [ config.boot.kernelPackages."ryzen-smu" ];

      systemd.services.ryzen-tdp-control = {
        description = "Apply Ryzen TDP limits (AC/Battery)";
        wantedBy = [ "multi-user.target" ];
        # systemd-modules-load: an early udev power_supply trigger must not
        # reach the unit before ryzen_smu exists (only the 5-minute watchdog
        # recovered from that). sleep.target: stop an in-flight run at the
        # freeze edge instead of letting suspend/hibernate kill it mid-flight
        # — the two 'timeout' failures in the journal (Nov 9 / Dec 7 2026)
        # were start-pre timeouts racing hibernation.
        after = [
          "systemd-logind.service"
          "systemd-modules-load.service"
        ];
        before = [ "sleep.target" ];
        conflicts = [ "sleep.target" ];

        unitConfig = {
          # Rate limiting disabled: plug/unplug transitions emit several
          # power_supply events in quick succession and each restart costs
          # settleDelaySec — the default 5-per-10s burst limit could drop
          # the final state for up to a watchdog interval after an AC flip.
          # (Interval 0 alone disables any rate limiting; the explicit burst
          # 0 was redundant and is dropped.)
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
          # The sleep above is the control process; a restart arriving during
          # it SIGTERMs it and systemd counts SIGTERM as failure for oneshot
          # commands (7 'signal' results in the journal) — declare it clean
          # (systemd's initrd-switch-root uses the same knob).
          SuccessExitStatus = "SIGTERM";
          # TimeoutStartSec covers ExecStartPre too — keep it above the
          # settle sleep or the unit dies before ryzenadj runs.
          TimeoutStartSec = "${toString (cfg.settleDelaySec + 10)}s";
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
