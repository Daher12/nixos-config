{
  pkgs,
  mainUser,
  ...
}:

{
  # nixos-upgrade evaluates the user-owned clone as root (git+file below).
  # Root's git refuses a repo owned by another account ("dubious ownership")
  # unless it is listed in safe.directory, and NixOS writes /etc/gitconfig
  # only under programs.git.enable. This scopes what root trusts to that one
  # directory (${mainUser} is already root-equivalent via the docker group).
  programs.git = {
    enable = true;
    config.safe.directory = [ "/home/${mainUser}/nixos-config" ];
  };

  system.autoUpgrade = {
    enable = true;
    dates = "05:00";
    operation = "boot";
    # git+file (not path:) so the build is the clone's committed HEAD and
    # carries its revision: a path: input has none, so
    # system.configurationRevision (lib/mkHost.nix) evaluated to null and
    # `nixos-version --configuration-revision` answered "unknown" for every
    # auto-upgrade. Untracked files are not part of the build.
    flake = "git+file:///home/${mainUser}/nixos-config#nix-media";
    randomizedDelaySec = "45min";
    flags = [ "-L" ];
  };

  systemd = {
    services = {
      nixos-upgrade = {
        # The upstream nixos-upgrade script performs NO git operations: with
        # a git+file: flake it builds the clone's committed HEAD, so without
        # this pull the daily 05:00 run re-stages a static tree forever and
        # the CI's weekly lock bump never reaches this host (verified against
        # the nixpkgs auto-upgrade module 2026-10-19; re-verified on 26.11,
        # 2026-12-27).
        # Runs as ${mainUser} so the pull writes as the clone's owner — work
        # tree and .git stay user-owned (root's own git access to the clone
        # is covered by programs.git.config.safe.directory above).
        # --ff-only aborts on a diverged clone
        # instead of merging, and GIT_TERMINAL_PROMPT=0 makes any credential
        # need a hard failure — a stuck unit would block the reboot chain.
        # Any pull failure fails the unit → hourly restart + ntfy push
        # (OnFailure already wired in ntfy.nix) and weekly-reboot aborts.
        environment.GIT_TERMINAL_PROMPT = "0";
        serviceConfig = {
          Restart = "on-failure";
          RestartSec = "1h";
          TimeoutStartSec = "30min";
          ExecStartPre = "${pkgs.util-linux}/bin/runuser -u ${mainUser} -- ${pkgs.git}/bin/git -C /home/${mainUser}/nixos-config pull --ff-only";
        };
      };

      weekly-reboot = {
        description = "Reboot into staged generation if idle";
        after = [ "network.target" ];
        wants = [ "network.target" ];

        serviceConfig = {
          Type = "oneshot";
          TimeoutStartSec = "2min";
          PrivateTmp = true;
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = "read-only";
        };

        path = with pkgs; [
          coreutils
          systemd
          procps
          gawk
        ];

        script = ''
          set -euo pipefail

          # Idempotency check
          CURRENT=$(readlink -f /run/current-system || echo "")
          NEXT=$(readlink -f /nix/var/nix/profiles/system || echo "")

          if [ -z "$CURRENT" ] || [ -z "$NEXT" ]; then
            echo "ERROR: Cannot resolve system profiles"
            exit 1
          fi

          if [ "$CURRENT" = "$NEXT" ]; then
            echo "Already on latest generation"
            exit 0
          fi

          # Verify upgrade succeeded. is-failed alone is NOT enough: with
          # Restart=on-failure (1h) a failed run sits in "activating
          # (auto-restart)" where is-failed is FALSE — the same trap the
          # nix-media-pipeline VM test caught in ntfy.nix's notifier. Result
          # keeps the last attempt's outcome; the ActiveState probe also
          # aborts while a retry is actually running (an hourly restart can
          # still be mid-build at Sun 07:30 — a reboot would kill it).
          if [ "$(systemctl show nixos-upgrade.service -p Result --value)" != "success" ] \
            || [ "$(systemctl show nixos-upgrade.service -p ActiveState --value)" != "inactive" ]; then
            echo "Last upgrade failed or is still running - aborting reboot"
            exit 1
          fi

          # Activity checks
          if pgrep -x "ffmpeg" >/dev/null 2>&1 || pgrep -x "HandBrakeCLI" >/dev/null 2>&1; then
            echo "Transcoding active - skipping reboot"
            exit 0
          fi

          LOAD=$(awk '{print int($1)}' /proc/loadavg)
          if [ "$LOAD" -gt 2 ]; then
            echo "High load: $LOAD - skipping reboot"
            exit 0
          fi

          # Uptime guard (prevent reboot loops)
          UPTIME_S=$(cut -d. -f1 /proc/uptime)
          if [ "$UPTIME_S" -lt 3600 ]; then
            echo "System recently booted - skipping reboot"
            exit 0
          fi

          echo "Applying staged update: $NEXT"
          shutdown -r +1 "NixOS update reboot"
        '';
      };
    };

    timers.weekly-reboot = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # 07:30, 09:30 and 11:30 — three tries per Sunday, because a skip
        # (transcode, load > 2, uptime < 1h) would otherwise park a staged
        # generation for a week (the script exits 0 on a skip, so nothing
        # pages). systemd lists the hours: `Sun 07,09,11:30`.
        OnCalendar = "Sun 07,09,11:30";
        Persistent = true;
      };
    };
  };
}
