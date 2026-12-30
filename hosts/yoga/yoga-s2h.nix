{
  lib,
  pkgs,
  ...
}:
{
  # Self-implemented suspend-then-hibernate (the classic pre-systemd-252
  # pattern), because systemd 260's built-in s2h never hibernates on this
  # machine — its RTC wakealarm fires ~1s before the BOOTTIME timerfd
  # deadline, so the wake is treated as manual and s2h exits silently
  # (sleep.c: `if (!woken_by_timer) return 0;`); logind's 30s resume
  # holdoff then re-triggers the lid and the cycle restarts forever.
  #
  # RE-ARMED 2026-10-18 (HIBERNATE_ENABLED=1 below). The "every hibernate
  # aborts" narrative was an artifact of the abort detector, not the
  # kernel: this kernel INJECTS the hibernation off-time into
  # CLOCK_BOOTTIME at resume, so a completed cycle ends with
  # uptime == wall-since-boot — which the old wall-vs-uptime-skew logic
  # read as "never powered off ⇒ in-place abort". Two verified real
  # cycles on 7.2.9-zen1 (2026-10-17 13:49 off ≈50s; 2026-10-18 00:24 off
  # ≈10min — itself misclassified as a deep abort, surviving only because
  # the lid was open) prove hibernate works on the fix-bearing kernel.
  # The usb 3-3 WARN, the "SMU is resuming" replay and the same-second
  # journal stamps are all NORMAL for a completed cycle. CVE-2026-98166
  # (TTM bulk_move UAF) is still fixed and worth having — 14+ clean
  # resumes/unwinds since, zero delayed oopses.
  # Re-arm discipline: run one supervised manual `systemctl hibernate`
  # first and expect the hook to log "hibernate cycle completed"; the
  # automated path only fires after a 2h battery suspend anyway. Full
  # campaign post-mortem in REPO_OVERVIEW Known Gotchas.
  #
  # How this hook works (single-deadline policy since 2026-11-29; the
  # 2026-10-19 open-lid two-window variant — window 1 re-suspend, window
  # 2 hibernate — is retired):
  #   pre suspend   on battery (lid close OR idle/lock_and_suspend — both
  #                 plain "suspend"): remember the hibernate deadline in
  #                 /run and arm every RTC wakealarm (0 first, then the
  #                 epoch — the standard dance; arming all rtcN because
  #                 the ACPI-bound one isn't identifiable). A still-valid
  #                 deadline from a previous cycle is kept
  #                 (spurious-wake path, see post suspend); an EXPIRED one
  #                 means the deferred hibernate was cut short by a
  #                 suspend — 120s retry, at most RETRY_MAX times. On AC: no
  #                 hibernate timer; instead arm the AC-loss guard
  #                 (AC_GUARD below).
  #   post suspend  woke >60s before deadline + lid open or AC →
  #                 manual wake, clear alarm and deadline. Woke >60s
  #                 early with lid closed on battery → spurious wake
  #                 (USB/BT etc.): clear only the alarm, KEEP the
  #                 deadline so the wake time doesn't slide +2h per
  #                 wake; logind's holdoff re-suspends and pre-suspend
  #                 re-arms the alarm. Deadline reached on battery →
  #                 hibernate whatever the lid says, handed to the hook's
  #                 own `hibernate` entry point (a transient unit that
  #                 starts at once and keeps asking logind until the
  #                 request is accepted; see RETRY LOOP below). Deadline
  #                 reached on AC →
  #                 clear, stay awake (checked BEFORE any lid logic —
  #                 this script must never hibernate or re-suspend on
  #                 AC). AC-guard fired: still on AC → re-arm the next
  #                 check-in and re-suspend (~15s awake per check-in);
  #                 on battery → the power died during sleep: hibernate
  #                 immediately at/below LOW_BAT, else open a normal 2h
  #                 window via the recheck transient unit. Manual wake or
  #                 a completed cycle clears all state.
  #   hibernate     entry point of the deferred hibernate
  #                 (schedule_hibernate below; $1=hibernate, no
  #                 SYSTEMD_SLEEP_ACTION). The machine is fully awake,
  #                 so the AC gate gets a second look here — the one
  #                 race the post:suspend checks cannot close. Holds a
  #                 handle-lid-switch block inhibitor and retries the
  #                 request until logind accepts it (RETRY LOOP below);
  #                 cancels on AC or a newly opened lid; gives up after
  #                 HIB_TRIES. The DECISION_FILE marker keeps
  #                 hook-external callers out (a manual `systemctl
  #                 hibernate` never enters this script, so there is
  #                 nobody to second-guess).
  #   pre hibernate stamp uptime+epoch for abort detection, then disable
  #                 zswap so swapped-out pages stop landing in the
  #                 compressed pool (they go straight to the disk
  #                 swapfile). Pool pages already stored stay — fault-back
  #                 is the only drain short of swapoff, which the resume
  #                 swapfile cannot take — so a big pool still inflates the
  #                 image and holds its swapfile slots (heavy-session
  #                 envelope: REPO_OVERVIEW). Best-effort: on a write
  #                 failure, hibernate anyway.
  #   post hibernate re-enable zswap (unconditional — covers resume AND
  #                 aborted attempts; there is no device to re-create, so
  #                 the old zram dance's failure modes — EBUSY, ENOENT,
  #                 the resume race — have no zswap equivalent), classify
  #                 the outcome (real resume ⇒
  #                 BOOTTIME−MONOTONIC divergence grew by the off-time,
  #                 logged as "cycle completed"; in-place abort ⇒
  #                 divergence unchanged, whatever the attempt took — see
  #                 ABORT DETECTION below) and respond: an abort always
  #                 re-suspends and retries in 2h (unattended) or stays
  #                 awake with a warning (lid open/AC). NO depth split
  #                 (2026-12-30): the former "SMU is resuming ⇒ reboot"
  #                 marker fires on every attempt, successes included —
  #                 see the response note in yoga-s2h.sh. Clear leftover
  #                 timer state either way.
  #
  # The 2h timer is deliberately long — a full cycle costs ≈1% battery
  # (measured 2026-09-07: 11h powered off, 35%→34%) — and it is not a
  # magic number: hibernating pays once the remaining absence exceeds
  # cycle_cost / (sleep_drain − hibernated_drain) ≈ 1% / (0.5%/h −
  # 0.1%/h) ≈ 2.5h past the deadline. Of the 49 timed suspends in the
  # journal (2026-11-08..29), 53% returned within 2h (37% within
  # 30min) and the rest stayed away a median of ~11h — at 2h the
  # machine is almost certainly in for a long stay, so a longer
  # deadline only adds sleep drain (3h would have skipped 1 of the 23
  # hibernates and cost ~0.4% extra on each of the other 22).
  #
  # NixOS pitfall: system-sleep hooks run with a minimal PATH — `grep`
  # was missing while `swapon` happened to resolve (journal 2026-09-05),
  # so the PATH is set explicitly. SYSTEMD_SLEEP_ACTION (not $2) is the
  # action discriminator. Applies to lid AND idle suspends, both of
  # which are plain "suspend" on battery.

  # Body lives in yoga-s2h.sh; the double strip drops its writer-added trailing blank line.
  environment.etc."systemd/system-sleep/yoga-s2h".source = pkgs.writeShellScript "yoga-s2h" ''
    export PATH="${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.util-linux
        pkgs.systemd
      ]
    }:$PATH"
    ${lib.removeSuffix "\n\n" (builtins.readFile ./yoga-s2h.sh)}
  '';
}
