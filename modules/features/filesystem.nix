{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.features.filesystem;

  resolvedBalanceFs =
    if cfg.btrfs.balanceFilesystems != [ ] then
      cfg.btrfs.balanceFilesystems
    else
      cfg.btrfs.scrubFilesystems;
in
{
  options.features.filesystem = {
    type = lib.mkOption {
      type = lib.types.enum [
        "ext4"
        "btrfs"
        "xfs"
        "zfs"
      ];
      default = "ext4";
      description = "Primary filesystem type (informational — only Btrfs receives active tuning via this module)";
    };

    enableFstrim = lib.mkOption {
      type = lib.types.nullOr lib.types.bool;
      default = null;
      description = "Enable periodic TRIM. Auto-detects: disabled for btrfs with discard=async";
    };

    btrfs = {
      autoScrub = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable automatic Btrfs scrubbing";
      };

      scrubFilesystems = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "/" ];
        description = "Filesystems to scrub";
      };

      autoBalance = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable monthly Btrfs balance";
      };

      balanceFilesystems = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Filesystems to balance (defaults to scrubFilesystems when empty)";
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.type == "btrfs") {
      features.filesystem = {
        btrfs.autoScrub = lib.mkDefault true;
        btrfs.autoBalance = lib.mkDefault true;
      };
    })

    # Fstrim auto-detection. Btrfs-specific computations deferred into branches
    # to avoid unconditional evaluation of config.fileSystems on non-btrfs hosts.
    {
      services.fstrim.enable =
        if cfg.enableFstrim != null then
          cfg.enableFstrim
        else if cfg.type != "btrfs" then
          true
        else
          (lib.attrNames (lib.filterAttrs (_: fs: (fs.fsType or null) == "btrfs") config.fileSystems) == [ ])
          || !lib.any (fs: lib.elem "discard=async" (fs.options or [ ])) (
            lib.attrValues (lib.filterAttrs (_: fs: (fs.fsType or null) == "btrfs") config.fileSystems)
          );

      # fstrim.interval not set: "weekly" is the upstream default.
    }

    (lib.mkIf (cfg.type == "btrfs" && cfg.btrfs.autoScrub) {
      services.btrfs.autoScrub = {
        enable = true;
        fileSystems = cfg.btrfs.scrubFilesystems;
        # interval not set: "monthly" is the upstream default.
      };
    })

    (lib.mkIf (cfg.type == "btrfs" && cfg.btrfs.autoBalance) {
      systemd.services.btrfs-balance = {
        description = "Monthly Btrfs balance";
        after = [ "local-fs.target" ];
        # Same guard rails as upstream btrfs-scrub: a balance running into a
        # suspend cycle would wedge IO, and shutdown must not wait on one.
        conflicts = [
          "shutdown.target"
          "sleep.target"
        ];
        before = [
          "shutdown.target"
          "sleep.target"
        ];
        serviceConfig = {
          Type = "oneshot";
          Nice = 19;
          IOSchedulingClass = "idle";
        };
        script = ''
          set -euo pipefail
          # -dusage=10 only: metadata balance (-musage) is discouraged —
          # btrfs-balance(8) says it "shouldn't typically be necessary", and
          # rebalancing metadata frees the headroom INSIDE metadata chunks
          # that keeps allocation working (btrfs dev position: "never balance
          # metadata"; known to wedge filesystems into ENOSPC).
          ${lib.concatMapStringsSep "\n" (
            fs: "${lib.getExe' pkgs.btrfs-progs "btrfs"} balance start -dusage=10 ${fs}"
          ) resolvedBalanceFs}
        '';
      };

      systemd.timers.btrfs-balance = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "monthly";
          Persistent = true;
          RandomizedDelaySec = "1h";
        };
      };
    })
  ];
}
