{ pkgs, ... }:

{
  systemd = {
    # Post-resume wifi heal for the EC rfkill wedge: after s2idle resume the
    # radio is sometimes left soft-blocked and connects fail generically
    # (journal 2026-10-24 22:49: 3-minute outage, healed only by a manual
    # rfkill toggle; the same EC state soft-blocks wifi at every boot, where
    # iwd's retry recovers it in seconds). Wait out the normal reconnect,
    # then cycle the radio once and give iwd 40s to reassociate. Always
    # exits 0.
    #
    # Resume idiom: jobs wanted by the sleep targets are queued at sleep
    # entry and run when the target is reached — i.e. at wake. With the
    # s2h flow that wake can be the RTC deadline wake at which the
    # deferred hibernate starts, so the instance meant to judge a resume
    # instead starts ~9s BEFORE the hibernation.
    # 2026-12-18, journal-proven: queued at the 17:46 suspend, started
    # 19:46:30.6 at the deadline wake; its 8s wait expired during the
    # ~10s image preallocation; frozen mid-check, it resumed at the image
    # resume (22:12:11) and cycled the radio at T+0/T+2.
    # Two guards against stale verdicts:
    #   * nap() checks the wall clock around every sleep — a jump >3s past
    #     the asked time means this unit was frozen through a sleep and
    #     would judge pre-sleep state → restart the wait. (This replaces
    #     the ActiveEnterTimestampMonotonic re-wait: a oneshot service's
    #     ActiveEnter timestamp is only set when ExecStart COMPLETES — at
    #     the image resume — so the pre-hibernate check always saw it
    #     empty. 0 "slept through hibernate entry" lines 2026-11-25 →
    #     2026-12-18.)
    #   * sleep_pending(): while systemd-hibernate/suspend.service is
    #     mid-ExecStart (the kernel freeze happens inside it), leave the
    #     radio alone and exit — the coming resume queues a fresh verdict.
    # A failed cycle gets one diagnostic line (visible networks / device
    # state / radio), then one deeper rung: a DEAF radio (empty scan — the
    # 2026-12-18 outage: firmware loaded cleanly twice, iwd stayed in
    # autoconnect_quick for >2min, the user's rfkill toggle at 22:13:07
    # restarted firmware without helping, only the reboot did) escalates to
    # an iwlwifi module reload. Networks visible but no connection is an
    # association problem the radio cycle already targets — no reload.
    # The reload uses the BOOTED system's modprobe and refuses the unload
    # unless the booted system's kernel-module tree still contains the
    # RUNNING kernel version, so a switch since boot cannot leave the
    # unload resolving against foreign modules (driver absent after thaw
    # is worse than the wedge). The guard checks the tree, not a
    # `modprobe -n` dry-run — for an already-loaded module that prints
    # NOTHING and exits 0 (live 2026-12-19), so a dry-run guard would
    # bail on exactly the state it is meant to vet.
    services.yoga-wifi-resume-heal = {
      description = "Post-resume wifi radio heal (EC rfkill wedge)";
      after = [
        "suspend.target"
        "hibernate.target"
      ];
      wantedBy = [
        "suspend.target"
        "hibernate.target"
      ];
      unitConfig.ConditionPathExists = "/sys/class/net/wlan0";
      serviceConfig = {
        Type = "oneshot";
        # Worst path: 8s wait + cycle(2+40) + crossing restart + cycle again
        # + diag + reload rung (20s wlan0 wait + 40s poll) + slack.
        TimeoutStartSec = "4min";
      };
      path = [
        pkgs.networkmanager
        pkgs.systemd
      ];
      script = ''
        # False = the wall clock jumped past the asked time: this unit was
        # frozen through a suspend/hibernate and everything it would judge
        # on the pre-sleep path is stale.
        # A radio the USER switched off stays off (2026-12-29): NM records
        # the software radio state it was given over D-Bus/nmcli in its
        # state file (persisted: /var/lib/NetworkManager), and nothing
        # else writes WirelessEnabled there — an rfkill/EC wedge leaves
        # it true. Without this gate an off radio read as "not connected"
        # after every resume and the heal switched it back on.
        # HEAL_NMSTATE is for the stub harness only (like HEAL_MODPROBE).
        nmstate=''${HEAL_NMSTATE:-/var/lib/NetworkManager/NetworkManager.state}
        if grep -qxE 'WirelessEnabled=false|NetworkingEnabled=false' "$nmstate" 2>/dev/null; then
          echo "wifi radio or networking disabled by user - not healing"
          exit 0
        fi
        nap() {
          local t0
          t0=$(date +%s)
          sleep "$1"
          [ $(( $(date +%s) - t0 )) -le $(( $1 + 3 )) ]
        }
        # Exact-line match: "deactivating" contains "activating".
        sleep_pending() {
          systemctl is-active systemd-hibernate.service systemd-suspend.service 2>/dev/null | grep -qx activating
        }
        # Match the full state token "100 (connected": a bare "connected"
        # pattern also matches "30 (disconnected)" and the heal would never
        # fire (caught in QC 2026-10-28).
        connected() {
          nmcli -t -f GENERAL.STATE device show wlan0 2>/dev/null | grep -q '100 (connected'
        }
        # One pass = resume wait → radio cycle → 40s poll. A nap that
        # crossed a sleep restarts the pass (never judge at T+0 of a
        # resume); at most 2 passes, then diagnostics.
        # radio_off is set while THIS unit has the radio switched off: a
        # crossing right after `nmcli radio wifi off` must not carry a
        # disabled radio into the next sleep or into the diagnostics
        # (an off radio scans nothing and would read as "deaf").
        radio_off=""
        radio_restore() {
          [ -n "$radio_off" ] || return 0
          # Failure is logged, never fatal: this runs under `set -e`, in the
          # main flow AND in the EXIT trap. radio_off stays set on failure so
          # the next radio_restore (the trap's, at the latest) asks again.
          if nmcli radio wifi on; then
            radio_off=""
          else
            echo "warn: turning the wifi radio back on failed - will retry"
          fi
        }
        # Last line of defence (2026-12-19): `set -e` ends this script on any
        # unguarded non-zero command and TimeoutStartSec ends it with SIGTERM —
        # both used to leave the radio OFF when they hit between the `off` and
        # the `on` (reproduced with the stub harness: exit 1, radio disabled).
        # The trap re-enables the radio on every exit.
        trap radio_restore EXIT
        passes=0
        while [ "$passes" -lt 2 ]; do
          passes=$((passes + 1))
          while ! nap 8; do
            echo "slept through a suspend/hibernate during the resume wait - restarting it"
          done
          if sleep_pending; then
            radio_restore
            echo "another sleep is in progress (s2h deadline wake) - leaving the radio alone"
            exit 0
          fi
          if connected; then
            echo "wifi connected after resume wait, no heal needed"
            exit 0
          fi
          echo "wlan0 not connected 8s after resume - cycling radio (EC rfkill wedge heal)"
          # Flag FIRST, then best-effort: a failed `off` may still have
          # reached NetworkManager (radio state unknown), so the restore
          # must not be skipped.
          radio_off=1
          nmcli radio wifi off || echo "warn: switching the wifi radio off failed - continuing"
          if ! nap 2; then
            continue
          fi
          radio_restore
          i=0
          crossed=""
          while [ "$i" -lt 20 ]; do
            if ! nap 2; then
              crossed=1
              break
            fi
            if connected; then
              echo "reconnected after radio cycle"
              exit 0
            fi
            i=$((i + 1))
          done
          if [ -z "$crossed" ]; then
            break
          fi
        done
        # Diagnostics: classify the failure before any deeper action.
        # visible=0 = deaf adapter (empty scan), visible>0 = association
        # /known-network problem. radio_restore first: an off radio is not
        # a deaf one. `|| true` is load-bearing on the captures below —
        # NixOS runs this script with `set -e`, and `grep -c` exits 1 on
        # zero matches (QC 2026-12-19: the deaf path died right here).
        radio_restore
        # A radio that stays off is a NetworkManager problem, not a deaf
        # adapter: an off radio scans nothing, would read as "deaf" below and
        # trigger the iwlwifi reload, which cannot fix a switched-off radio.
        if [ "$(nmcli -t radio wifi 2>/dev/null)" != "enabled" ]; then
          echo "wifi radio still off after restore - NetworkManager problem, no reload"
          exit 0
        fi
        visible=$(nmcli -t -f SSID device wifi list --rescan no 2>/dev/null | grep -c . || true)
        state=$(nmcli -t -f GENERAL.STATE device show wlan0 2>/dev/null || true)
        radio=$(nmcli -t radio wifi 2>/dev/null || true)
        echo "diag: visible=$visible state=$state radio=$radio"
        # Never start a driver reload into a sleep: frozen mid-unload, the
        # resume image would carry a driver-less device.
        if sleep_pending; then
          echo "another sleep is in progress - leaving the radio alone"
          exit 0
        fi
        if [ "$visible" -gt 0 ] 2>/dev/null; then
          echo "networks visible but wlan0 not connected - association problem, no reload"
          exit 0
        fi
        # Deaf radio: escalate to a full driver reload — deeper than the
        # firmware restart an rfkill toggle does, same reset class as the
        # reboot that fixed the 2026-12-18 outage. Live-proven 2026-12-19:
        # a fresh iwlwifi load re-probes, iwd and NM re-adopt the new
        # wiphy on their own and reconnect in ~2s. Harmless elsewhere —
        # it only runs when wifi has been dead ~2min with an empty scan.
        # Env hooks are for the stub harness only; unset at runtime the
        # defaults below are used.
        modprobe=''${HEAL_MODPROBE:-/run/booted-system/sw/bin/modprobe}
        sysmod=''${HEAL_SYSMOD:-/sys/module}
        kmoddir=''${HEAL_KMODDIR:-/run/booted-system/kernel-modules}
        if [ ! -x "$modprobe" ] || [ ! -d "$kmoddir/lib/modules/$(uname -r)" ]; then
          echo "iwlwifi reload unavailable (booted-system/kernel mismatch) - giving up; reboot needed"
          exit 0
        fi
        echo "deaf radio after resume - reloading iwlwifi"
        # Sequential removal, dependency order: kmod's multi-module -r
        # (modprobe -r iwlmvm iwlwifi) validates the usage counts of ALL
        # listed modules UPFRONT — with iwlmvm still holding iwlwifi it
        # aborts with "Module iwlwifi is in use" although a removal in
        # dependency order would succeed (dry-run-proven 2026-12-18; the
        # multi-arg form never removes anything).
        if ! "$modprobe" -r iwlmvm 2>/dev/null; then
          echo "iwlmvm unload failed - giving up; reboot needed"
          exit 0
        fi
        if ! "$modprobe" -r iwlwifi 2>/dev/null; then
          # kmod exits non-zero even when the removal DID happen — live
          # 2026-12-19: "-r iwlwifi" printed "rmmod: ERROR: missing
          # module name" + FATAL yet the module was gone (the fresh load
          # after it re-probed a new wiphy). Trust sysfs, not the exit
          # code.
          if [ -e "$sysmod/iwlwifi" ]; then
            # Genuinely still loaded: half-removed state (iwlmvm gone,
            # iwlwifi without its op-mode = dead wifi) — restore the
            # op-mode before giving up; a re-registering op-mode recovers
            # a running iwlwifi.
            "$modprobe" iwlmvm 2>/dev/null || true
            "$modprobe" iwlwifi 2>/dev/null || true
            echo "iwlwifi unload failed - op-mode restored; reboot needed"
            exit 0
          fi
        fi
        # Fresh iwlwifi probe auto-requests the iwlmvm op-mode.
        if ! "$modprobe" iwlwifi; then
          echo "iwlwifi load failed after unload - reboot needed"
          exit 0
        fi
        i=0
        while [ "$i" -lt 10 ] && [ ! -e /sys/class/net/wlan0 ]; do
          nap 2 || { echo "slept through a suspend during iwlwifi reload - stopping (state stale)"; exit 0; }
          i=$((i + 1))
        done
        if [ ! -e /sys/class/net/wlan0 ]; then
          echo "wlan0 did not come back after iwlwifi reload - reboot needed"
          exit 0
        fi
        nmcli radio wifi on || echo "warn: enabling the wifi radio after the iwlwifi reload failed"
        i=0
        while [ "$i" -lt 20 ]; do
          if connected; then
            echo "reconnected after iwlwifi reload"
            exit 0
          fi
          nap 2 || { echo "slept through a suspend after iwlwifi reload - stopping (state stale)"; exit 0; }
          i=$((i + 1))
        done
        echo "still not connected after iwlwifi reload - reboot needed"
        exit 0
      '';
    };
  };
}
