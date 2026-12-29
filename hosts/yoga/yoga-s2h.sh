
DEADLINE_FILE=/run/yoga-s2h-deadline
HIBSTATE_FILE=/run/yoga-s2h-hibstate
DECISION_FILE=/run/yoga-s2h-decision
GUARD_FILE=/run/yoga-s2h-acguard
ATTEMPT_FILE=/run/yoga-s2h-attempt
RETRY_FILE=/run/yoga-s2h-retries
DELAY=7200 # suspend phase before hibernate (seconds; math in the header)
# Interrupted deferred hibernate: a suspend that pre-empts the entry
# leaves an expired deadline, and pre:suspend then wakes the machine
# again after RETRY_DELAY instead of a whole DELAY — at most RETRY_MAX
# times in a row.
RETRY_DELAY=120
RETRY_MAX=3
# RETRY LOOP (2026-12-15). logind (systemd 262.2) answers a sleep
# request with "Action suspend already in progress" while the previous
# sleep job is still being retired — up to ~52s after a resume — and
# its 30s lid holdoff runs on CLOCK_MONOTONIC from the START of that
# job, so a slow way into sleep (user.slice freeze timeout etc.) uses
# it up before the machine even sleeps and logind re-applies the
# closed lid right after the next resume (1.3s observed). One
# `systemctl hibernate` per window was therefore lost three times in a
# row. The entry below holds a `handle-lid-switch` block inhibitor
# and asks again every HIB_WAIT until accepted. S2H_HIB_TRIES /
# S2H_HIB_WAIT exist for the VM harness (tests/s2h-harness.sh), which
# runs the loop with 3 tries and a 1s wait.
HIB_TRIES=${S2H_HIB_TRIES:-30}
HIB_WAIT=${S2H_HIB_WAIT:-3}
# AC-loss guard: a suspend that starts on AC arms no hibernate timer —
# and NOTHING wakes the machine when the power goes away mid-sleep
# (neither AC nor battery is a wake source in /proc/acpi/wakeup on
# this firmware; observed 2026-11-27/28). Left alone it s2idles
# (~0.25-0.5%/h) until the battery is empty and the session dies with
# it. The guard arms an RTC check-in every AC_GUARD while sleeping on
# AC: still on AC → back to sleep (~15s awake per check-in; the
# lockscreen may flash); on battery → immediate hibernate at/below
# LOW_BAT, else a normal 2h window. 12h covers every unplug above
# ~6% charge at sleep time; 8-12h both safe, 12h = fewest wakes.
AC_GUARD=43200
LOW_BAT=25 # guard fired on battery: hibernate at/below this capacity (%)
# HIBERNATE_ENABLED gates the automated deadline hibernate (the 2h
# window armed in pre:suspend). Re-arm history and the supervised-test
# advice for re-arming live in the header (RE-ARMED 2026-10-18).
# Flip to 0 to re-park.
HIBERNATE_ENABLED=1
# ABORT DETECTION: this kernel INJECTS the hibernation off-time into
# CLOCK_BOOTTIME (/proc/uptime) at resume. (Rewritten 2026-10-18 after
# a false positive — the wall-vs-uptime-skew story is in the header.)
# Correct discriminator:
# CLOCK_MONOTONIC never includes injected or suspended time, so the
# BOOTTIME−MONOTONIC divergence grows by the off-duration on a real
# resume and is unchanged on an in-place abort:
#   real resume    ⇒ off_grew > RESUME_OFF_MIN (fastest power press
#                    + POST + restore ≥ ~25s in practice)
#   in-place abort ⇒ off_grew <= RESUME_OFF_MIN, whatever the attempt
#                    took. No minimum attempt time (2026-12-29): the old
#                    `up_grew > ABORT_UPTIME` gate left fast aborts
#                    without any response — disarmed, machine left awake
#                    on battery — and the `systemctl is-failed` fallback
#                    meant for them could never fire: this hook runs
#                    inside systemd-hibernate.service, which is still
#                    `activating` until the post hooks return.
# If monotonic can't be read, detection is skipped entirely
# (fail-safe: no reboot decision on missing data).
RESUME_OFF_MIN=10
TOLERANCE=60 # wake within this window of the deadline = timer wake
# The kernel can abort a hibernate yet have the write() to
# /sys/power/state return success — observed 2026-09-06 23:38 (usb
# device failed during freeze-phase device suspend, no image
# written, systemd-hibernate.service NOT failed, no error logged)
# — so only the clock check above detects aborts; no unit-state
# probe can (see ABORT DETECTION).

log() { echo "yoga-s2h: $*"; }
on_ac() {
  # Glob, not a hardcoded ADP0: both companion probes (pkgs/is-on-ac,
  # ryzen-tdp) glob too — a firmware/driver supply rename must not
  # silently read "battery" forever (the RTC deadline would then be
  # armed on AC, the exact state the guards exist to prevent).
  for f in /sys/class/power_supply/*/online; do
    [ -r "$f" ] || continue
    [ "$(cat "$f" 2>/dev/null)" = "1" ] && return 0
  done
  return 1
}
lid_open() { grep -qs '^state:.*open' /proc/acpi/button/lid/*/state; }
now_uptime() { cut -d' ' -f1 /proc/uptime | cut -d. -f1; }
# CLOCK_MONOTONIC seconds, taken from the newest journal record's
# kernel timestamp (no plain-shell clock exposes monotonic). Prints
# nothing on failure — callers must treat that as "detection
# unavailable".
now_mono() { journalctl -n 1 --no-pager -o short-monotonic 2>/dev/null | grep -oE '\[[ ]*[0-9]+\.' | tr -d '[ .'; }
arm_rtcs() {
  armed=0
  for f in /sys/class/rtc/rtc*/wakealarm; do
    [ -w "$f" ] || continue
    echo 0 > "$f" 2>/dev/null
    echo "$1" > "$f" 2>/dev/null && armed=1
  done
  [ "$armed" = 1 ] || log "WARNING: failed to arm any RTC wakealarm"
}
clear_alarms() {
  for f in /sys/class/rtc/rtc*/wakealarm; do
    [ -w "$f" ] || continue
    echo 0 > "$f" 2>/dev/null
  done
}
disarm() {
  clear_alarms
  rm -f "$DEADLINE_FILE" "$RETRY_FILE"
}
# Battery capacity (%) of the first battery-class supply. 100 when
# unreadable — "not low" is the safe default: a read failure must
# never TRIGGER a hibernate.
battery_capacity() {
  for d in /sys/class/power_supply/*; do
    [ "$(cat "$d/type" 2>/dev/null)" = "Battery" ] || continue
    c=$(cat "$d/capacity" 2>/dev/null)
    [ -n "$c" ] && {
      echo "$c"
      return
    }
  done
  echo 100
}
# Raw readings for the decision log: verdict lines record WHAT was
# read, so a wrong decision is diagnosable from one journal line
# instead of a journal-binary scan plus upower history (the
# 2026-11-29 "hibernated on power" report needed exactly that).
power_state() {
  ac="?"
  for f in /sys/class/power_supply/*/online; do
    [ -r "$f" ] || continue
    ac=$(cat "$f" 2>/dev/null)
    [ -n "$ac" ] || ac="?"
    break
  done
  bat="?"
  for d in /sys/class/power_supply/*; do
    [ "$(cat "$d/type" 2>/dev/null)" = "Battery" ] || continue
    bat="$(cat "$d/status" 2>/dev/null || echo "?")/$(cat "$d/capacity" 2>/dev/null || echo "?")%"
    break
  done
  if lid_open; then lid=open; else lid=closed; fi
  echo "[ac=$ac bat=$bat lid=$lid]"
}
# Wakeup IRQ of the last resume (post:suspend only): 9 = ACPI SCI
# (RTC/lid/power button); anything else points at a device (USB etc.).
wakeup_irq() { cat /sys/power/pm_wakeup_irq 2>/dev/null || echo "?"; }
# Next AC-guard check-in: state file + RTC alarm. Leaves the epoch in
# guard_deadline for the caller's log line — not stdout, because
# arm_rtcs may log a warning there and a $(…) capture would fold it
# into the timestamp.
arm_guard() {
  guard_deadline=$(( $(date +%s) + AC_GUARD ))
  echo "$guard_deadline" > "$GUARD_FILE"
  arm_rtcs "$guard_deadline"
}
# Deferred hibernate: post:suspend hands off to the `hibernate:*`
# entry below through a transient unit (logind refuses in-hook sleep
# requests). The unit starts AT ONCE — no `--on-active` timer: a
# monotonic transient timer freezes with the machine when logind
# re-suspends right after the RTC wake, then blocks the next
# `systemd-run` of the same unit ("already loaded", 2026-12-15
# 20:31), and at the default AccuracySec=1min "3s" can be a minute
# late even unperturbed. Leftovers of a previous window are stopped
# first so a frozen instance cannot collide.
schedule_hibernate() {
  echo hibernate > "$DECISION_FILE"
  # Stop leftovers of a previous window in any load state (is-active
  # misses activating/deactivating). Skip not-found units: bare `stop`
  # returns rc 5 there and would warn on every clean hand-off. The
  # .timer name is a leftover of the pre-2026-12-15 design but is
  # still stopped defensively — a frozen instance of it triggered the
  # original "already loaded" collision.
  for u in yoga-s2h-hibernate.timer yoga-s2h-hibernate.service; do
    [ "$(systemctl show -p LoadState --value "$u" 2>/dev/null)" = "not-found" ] && continue
    systemctl stop "$u" || log "WARNING: could not stop stale $u"
  done
  if systemd-run --collect --unit=yoga-s2h-hibernate -- /etc/systemd/system-sleep/yoga-s2h hibernate; then
    log "hibernate handed to a transient unit (logind refuses in-hook requests)"
  else
    rm -f "$DECISION_FILE"
    log "WARNING: failed to schedule hibernate"
  fi
}
# Re-suspend / abort responses never suspend straight from a hook
# (logind refuses in-hook requests, and a direct suspend right after
# an RTC wake freezes yoga-wifi-resume-heal mid-wait → premature radio
# cycle): deferred 15s through the shared recheck unit.
# AccuracySec=1s because transient timers default to 1min — a
# nominal 15s could otherwise fire at ~75s.
schedule_recheck() {
  systemd-run --collect --unit=yoga-s2h-recheck --on-active=15s --timer-property=AccuracySec=1s -- /etc/systemd/system-sleep/yoga-s2h recheck
}
# pre:suspend: a suspend that starts while a deferred hibernate or a
# recheck is still pending would freeze its transient unit along with
# the machine (monotonic timers stand still in sleep) and let it fire
# at some later wake — the 2026-12-15 "timer already loaded" mess.
# Stopped here; the interrupted hibernate comes back through the
# short-retry rule in pre:suspend. A pending decision goes with its
# unit — EXCEPT `reboot`: the deep-abort response must survive any
# number of suspends, and its recheck unit is what executes it.
# --no-block: this runs inside the suspend path and must never wait
# on a unit that is slow to die.
stop_stale_units() {
  if [ "$(cat "$DECISION_FILE" 2>/dev/null)" != "reboot" ]; then
    systemctl stop --no-block yoga-s2h-recheck.timer yoga-s2h-recheck.service 2>/dev/null || true
    rm -f "$DECISION_FILE"
  fi
  systemctl stop --no-block yoga-s2h-hibernate.timer yoga-s2h-hibernate.service 2>/dev/null || true
}
# Post-mortem of the usb 3-3 (AX210 BT) hunt, kept so nobody retries
# it: the "usb 3-3: WARN: invalid context state" abort could NOT be
# fixed at the USB level — tried (2026-09-07/08): bound+active,
# interface-unbound, device-unbound (→ usb_dev_restore -107
# instead), bound+runtime-suspended via rfkill, device-level
# authorized 0→1 re-enumeration, and a full xHCI controller driver
# rebind — every hibernate from a running session aborted, and the
# rebind demonstrably didn't change the WARN. The bridge through a
# suspend cycle failed identically (2026-10-17 attempt #14, on a
# kernel carrying the CVE-2026-98166 fix), so the "only hibernate
# right after an s2idle wake" theory was wrong too. The USB WARN is
# a symptom of the abort, not its cause: the abort happens earlier,
# in the amdgpu/ACPI S4 entry path (see header), and the WARN is just
# noise while unwinding. The USB stack is left alone.

case "$1:${SYSTEMD_SLEEP_ACTION:-}" in
  recheck:*)
    # The transient unit runs the hook with $1=recheck and no
    # SYSTEMD_SLEEP_ACTION (that env var only exists in the real
    # system-sleep context), so the case word is "recheck:". A bare
    # "recheck)" pattern never matched and the abort response was
    # silently skipped (fixed 2026-09-09). "recheck:*" also covers a
    # hypothetical in-hook re-entry with an action set.
    # Deferred from post:suspend (AC-guard check-ins and AC-loss
    # re-suspends) and post:hibernate (abort response) via
    # systemd-run (logind refuses in-hook sleep/reboot requests).
    # Acts on the decision recorded there, re-checked against fresh
    # lid/AC state at fire time.
    [ -r "$DECISION_FILE" ] || exit 0
    decision=$(cat "$DECISION_FILE")
    # A hibernate marker belongs to the deferred-hibernate unit,
    # not to this path — leave it for the `hibernate:` entry point.
    [ "$decision" != "hibernate" ] || exit 0
    rm -f "$DECISION_FILE"
    if [ "$decision" = "ac-guard" ]; then
      # AC-guard follow-up: post:suspend already evaluated power and
      # (re-)armed the guard or the hibernate window where needed —
      # this only executes the re-suspend 15s out; pre:suspend
      # decides fresh at suspend time. Unconditional on purpose: an
      # AC sleep is nearly always an idle suspend with the lid OPEN,
      # so lid state cannot mean "user here" (an early wake can, and
      # post:suspend handled that before recording this decision).
      log "ac-guard recheck: re-suspending $(power_state)"
      # A refused suspend is logged, never silent: on 2026-12-15 the
      # 16:30 re-suspend was declined ("Action suspend already in
      # progress") and nothing recorded it.
      systemctl suspend || log "WARNING: ac-guard re-suspend refused (logind still busy?) - the next lid event or idle suspend has to do it $(power_state)"
    elif lid_open; then
      log "post-abort recheck: lid is open, staying awake ($decision dropped) $(power_state)"
    elif on_ac; then
      log "post-abort recheck: on AC, staying awake ($decision dropped) $(power_state)"
    elif [ "$decision" = "reboot" ]; then
      log "rebooting after deep-aborted hibernate (amdgpu was suspended+unwound)"
      systemctl reboot
    else
      log "re-suspending after aborted/refused hibernate (hibernate retry in 2h) $(power_state)"
      systemctl suspend || log "WARNING: re-suspend refused (logind still busy?) - the next lid event or idle suspend has to do it $(power_state)"
    fi
    ;;
  hibernate:*)
    # Entry point of the deferred hibernate (schedule_hibernate;
    # $1=hibernate, no SYSTEMD_SLEEP_ACTION → case word
    # "hibernate:"). The machine is fully awake here, so the AC gate
    # gets a second look — the one race the post:suspend checks
    # cannot close (AC plugged in since the RTC wake, or an AC
    # reading still settling right after it). The DECISION_FILE marker
    # keeps callers outside this hook out: a manual `systemctl
    # hibernate` never enters this script, so an unmarked invocation
    # is unexpected and ignored loudly.
    #
    # logind 262.2 refuses a sleep request while the previous sleep
    # job is still being retired, and — its 30s lid holdoff running
    # on CLOCK_MONOTONIC from the START of that job — can re-apply
    # the closed lid right after a resume whose way into sleep was
    # slow (see RETRY LOOP above). Hence the inhibitor and the retry
    # loop: the `handle-lid-switch` block lock keeps logind from
    # re-suspending the machine WHILE THE LOOP IS STILL ASKING, and
    # every refusal is simply asked again. Scope (corrected
    # 2026-12-29): `systemctl hibernate` is asynchronous — it returns
    # once the request is enqueued (systemctl(1)) — so the lock dies
    # with this unit the moment an ask is accepted; it does NOT cover
    # the image write or the resume. That window needs no lock: logind
    # itself refuses a suspend while the hibernate job is in progress.
    if [ ! -r "$DECISION_FILE" ] || [ "$(cat "$DECISION_FILE" 2>/dev/null)" != "hibernate" ]; then
      log "deferred hibernate without hook marker - ignoring"
      exit 0
    fi
    rm -f "$DECISION_FILE"
    if on_ac; then
      disarm
      log "deferred hibernate: on AC at fire time - cancelled $(power_state)"
      exit 0
    fi
    # A lid that opens DURING the loop is the user; one that was open
    # at entry is not (deadline policy: hibernate whatever the lid
    # says).
    lid_open_at_entry=false
    lid_open && lid_open_at_entry=true
    # Bounded on purpose: if the loop outlives the lock (slow
    # refusals), logind may re-suspend — pre:suspend stops this unit
    # and the short-retry rule brings the hibernate back.
    ( exec systemd-inhibit --what=handle-lid-switch --who="yoga-s2h" --why="deferred hibernate in progress" --mode=block sleep "$(( HIB_TRIES * (HIB_WAIT + 1) + 10 ))" ) &
    inhibitor_pid=$!
    # Confirmation wait: a request fired before the lock is
    # registered loses the race against logind's immediate
    # re-suspend. Bounded at 2s — without the lock the loop still
    # runs, just without the protection.
    confirmed=false
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      if systemd-inhibit --list --no-pager 2>/dev/null | grep -q yoga-s2h; then
        confirmed=true
        break
      fi
      sleep 0.2
    done
    log "deferred hibernate: executing $(power_state) (lid inhibitor ${confirmed})"
    # Marker for the refusal path: pre:hibernate consumes it, so it
    # survives ONLY a logind-level refusal (inhibitor, "Not enough
    # swap space", "already in progress") — i.e. no hook ever ran
    # and nothing else recovers. A non-zero exit after a REAL attempt
    # is answered by post:hibernate instead (deep abort ⇒ reboot,
    # shallow ⇒ re-suspend); retrying or suspending here would race
    # that decision (a suspend would preempt the 15s reboot timer).
    outcome=gaveup
    tries=0
    while [ "$tries" -lt "$HIB_TRIES" ]; do
      if on_ac; then
        outcome=ac
        break
      fi
      if [ "$lid_open_at_entry" = false ] && lid_open; then
        outcome=lid
        break
      fi
      touch "$ATTEMPT_FILE"
      tries=$(( tries + 1 ))
      if systemctl hibernate; then
        outcome=done
        break
      fi
      if [ ! -e "$ATTEMPT_FILE" ]; then
        outcome=attempted
        break
      fi
      if [ "$tries" -lt "$HIB_TRIES" ]; then
        log "deferred hibernate attempt $tries/$HIB_TRIES refused $(power_state) - asking again in ${HIB_WAIT}s"
        sleep "$HIB_WAIT"
      fi
    done
    rm -f "$ATTEMPT_FILE"
    kill "$inhibitor_pid" 2>/dev/null
    case "$outcome" in
      # post:hibernate has answered (resume or abort); it disarms.
      done|attempted) exit 0 ;;
      ac)
        disarm
        log "deferred hibernate cancelled: on AC during the retry loop - staying awake $(power_state)"
        ;;
      lid)
        disarm
        log "deferred hibernate cancelled: lid opened during the retry loop - staying awake $(power_state)"
        ;;
      *)
        # Nothing else recovers this window: as before 2026-12-15 —
        # give the deadline up (pre:suspend opens a fresh 2h window)
        # and defer the re-suspend 15s via the shared recheck unit
        # like every other re-suspend — NEVER a direct suspend: this
        # fires seconds after the RTC wake, inside
        # yoga-wifi-resume-heal's 8s post-resume wait, and freezing
        # that unit mid-wait causes the premature radio cycle
        # documented for hibernate crossings. The recheck re-evaluates
        # lid/AC at fire time, so a lid opened within the 15s stays
        # awake.
        disarm
        if lid_open || on_ac; then
          log "WARNING: deferred hibernate refused ${tries} times - giving up; lid open or on AC, leaving system awake $(power_state)"
        else
          log "WARNING: deferred hibernate refused ${tries} times - giving up $(power_state) - re-suspend in 15s, retry in 2h"
          echo resuspend > "$DECISION_FILE"
          if schedule_recheck; then
            log "give-up response (resuspend) deferred 15s"
          else
            rm -f "$DECISION_FILE"
            log "WARNING: failed to schedule re-suspend"
          fi
        fi
        ;;
    esac
    ;;
  pre:suspend)
    # Frozen transient units of an interrupted cycle go first (see
    # stop_stale_units).
    stop_stale_units
    if on_ac; then
      # No hibernate deadline on AC — but arm the AC-loss guard
      # (AC_GUARD above): unplugging mid-sleep wakes nothing on this
      # firmware, so the guard is the only thing standing between an
      # AC sleep and a dead battery.
      disarm
      rm -f "$GUARD_FILE"
      arm_guard
      log "suspend on AC: no hibernate timer, AC check at $(date -d @"$guard_deadline" 2>/dev/null || echo "$guard_deadline") $(power_state)"
    elif [ "$HIBERNATE_ENABLED" != "1" ]; then
      # Hibernate parked → no RTC timer either: waking every 2h
      # just to re-suspend would cost ~0.4% battery per cycle for
      # nothing. A plain unbounded s2idle is the whole policy
      # while parked (~0.25-0.5%/h).
      disarm
      rm -f "$GUARD_FILE"
      log "suspend on battery: hibernate parked, no RTC timer $(power_state)"
    else
      now=$(date +%s)
      rm -f "$GUARD_FILE"
      deadline=""
      if [ -r "$DEADLINE_FILE" ]; then
        pending=$(cat "$DEADLINE_FILE")
        # A wake with the lid still closed wasn't the user (see
        # post:suspend) — keep the original deadline instead of
        # pushing hibernation out by another full DELAY per
        # spurious wake.
        if [ "$pending" -gt "$now" ] 2>/dev/null && ! lid_open; then
          deadline=$pending
          log "keeping pending hibernate deadline (spurious-wake path) $(power_state)"
        elif [ "$pending" -le "$now" ] 2>/dev/null; then
          # Expired: the deferred hibernate was cut short by this
          # suspend (post:suspend keeps the deadline until
          # pre:hibernate or give-up precisely so this is visible).
          # Short retry, counted; after RETRY_MAX a fresh DELAY.
          retries=$(cat "$RETRY_FILE" 2>/dev/null)
          [ -n "$retries" ] || retries=0
          retries=$(( retries + 1 ))
          if [ "$retries" -le "$RETRY_MAX" ]; then
            echo "$retries" > "$RETRY_FILE"
            deadline=$(( now + RETRY_DELAY ))
            log "hibernate interrupted before it ran: short retry #$retries/$RETRY_MAX at $(date -d @"$deadline" 2>/dev/null || echo "$deadline") $(power_state)"
          else
            rm -f "$RETRY_FILE"
            deadline=$(( now + DELAY ))
            log "hibernate still not achieved after $RETRY_MAX short retries: fresh window at $(date -d @"$deadline" 2>/dev/null || echo "$deadline") $(power_state)"
          fi
        fi
      fi
      if [ -z "$deadline" ]; then
        deadline=$(( now + DELAY ))
      fi
      echo "$deadline" > "$DEADLINE_FILE"
      arm_rtcs "$deadline"
      log "suspend on battery: hibernate at $(date -d @"$deadline" 2>/dev/null || echo "$deadline") $(power_state)"
    fi
    ;;
  post:suspend)
    now=$(date +%s)
    # --- AC-loss guard (checked BEFORE the deadline logic;
    # pre:suspend arms exactly one of the two state files) ---
    if [ -r "$GUARD_FILE" ] && [ ! -r "$DEADLINE_FILE" ]; then
      guard=$(cat "$GUARD_FILE")
      g_remaining=$(( guard - now ))
      rm -f "$GUARD_FILE"
      clear_alarms
      if [ "$g_remaining" -gt "$TOLERANCE" ] && { on_ac || lid_open; }; then
        # Woke well before the check-in and either still on AC or the
        # lid is open: the user (same rule as the battery deadline's
        # manual wake — an open-lid wake cannot be told apart from a
        # spurious one). Guard duty over; Noctalia re-suspends on
        # idle and pre:suspend arms fresh state then.
        log "manual wake ${g_remaining}s before AC check: guard cleared $(power_state) irq=$(wakeup_irq)"
        exit 0
      fi
      if on_ac; then
        # Check-in reached, still on AC: book the next one and go
        # back to sleep — awake ~15s per check-in.
        arm_guard
        echo ac-guard > "$DECISION_FILE"
        log "AC check reached, still on AC: next check at $(date -d @"$guard_deadline" 2>/dev/null || echo "$guard_deadline"), re-suspending $(power_state) irq=$(wakeup_irq)"
        if ! schedule_recheck; then
          log "WARNING: failed to schedule re-suspend"
        fi
        exit 0
      fi
      # On battery with a guard file: AC was lost during sleep. A
      # timer wake — or a closed-lid early wake, i.e. a spurious one —
      # switches to the battery policy right away (an open-lid early
      # wake was the user and never gets here).
      bat_cap=$(battery_capacity)
      if [ "$HIBERNATE_ENABLED" = "1" ] && [ "$bat_cap" -le "$LOW_BAT" ] 2>/dev/null; then
        clear_alarms
        # A now-expired deadline: if a suspend pre-empts the entry,
        # pre:suspend's short-retry rule brings this hibernate back in
        # RETRY_DELAY instead of leaving a <=LOW_BAT machine in a
        # plain 2h s2idle.
        date +%s > "$DEADLINE_FILE"
        log "AC lost during sleep, battery at $bat_cap% (<= $LOW_BAT): hibernating $(power_state) irq=$(wakeup_irq)"
        schedule_hibernate
        exit 0
      fi
      echo ac-guard > "$DECISION_FILE"
      log "AC lost during sleep, battery at $bat_cap%: opening a normal hibernate window $(power_state) irq=$(wakeup_irq)"
      if ! schedule_recheck; then
        log "WARNING: failed to schedule re-suspend"
      fi
      exit 0
    fi
    [ -r "$DEADLINE_FILE" ] || exit 0
    deadline=$(cat "$DEADLINE_FILE")
    remaining=$(( deadline - now ))
    if [ "$remaining" -gt "$TOLERANCE" ]; then
      if lid_open || on_ac; then
        disarm
        rm -f "$GUARD_FILE"
        log "manual wake ${remaining}s before deadline: timer cleared $(power_state) irq=$(wakeup_irq)"
      else
        # Lid still closed + still on battery + far from the
        # deadline = spurious wake (USB/BT device, etc.), not the
        # user. Clear only the RTC alarm (pre:suspend on logind's
        # re-suspend re-arms it); KEEP the deadline file so the
        # hibernate time doesn't slide out by 2h per wake.
        clear_alarms
        log "spurious wake ${remaining}s before deadline: deadline kept, will re-suspend $(power_state) irq=$(wakeup_irq)"
      fi
    elif on_ac; then
      # Checked BEFORE the hibernate branch: AC plugged mid-window
      # (without waking the machine) must keep the machine awake
      # whatever the lid says — this script must never hibernate or
      # re-suspend on AC.
      disarm
      rm -f "$GUARD_FILE"
      log "timer reached but on AC: staying awake $(power_state) irq=$(wakeup_irq)"
    else
      clear_alarms
      rm -f "$GUARD_FILE"
      if [ "$HIBERNATE_ENABLED" = "1" ]; then
        # NO disarm here (2026-12-15): the deadline stays until
        # pre:hibernate or the entry's give-up/cancel, so a suspend
        # that pre-empts the entry is recognised as an interrupted
        # hibernate (short retry in pre:suspend) instead of silently
        # opening a fresh 2h window.
        log "suspend deadline reached: hibernating $(power_state) irq=$(wakeup_irq)"
        schedule_hibernate
      elif lid_open; then
        disarm
        # Parked + open lid: logind's lid holdoff does not apply
        # (the lid is open), so the machine simply stays awake until
        # Noctalia's idle timer suspends it again.
        log "suspend window elapsed (hibernate parked): staying awake until the next idle suspend $(power_state)"
      else
        disarm
        # Hibernation parked (see HIBERNATE_ENABLED above): disarm
        # only — logind's lid holdoff re-suspends the closed lid and
        # pre:suspend opens a fresh 2h window. Costs ~30s awake per
        # 2h (~0.4% battery) while keeping the cycle observable in
        # the journal.
        log "suspend window elapsed (hibernate parked): re-suspending $(power_state)"
      fi
    fi
    ;;
  pre:hibernate)
    # A leftover attempt marker means the previous `systemctl
    # hibernate` was refused before any hook ran (the `hibernate:`
    # entry already handled the refusal); a fresh attempt just
    # clears it.
    rm -f "$ATTEMPT_FILE"
    # The deadline has done its job (automated and manual hibernate
    # alike): clear it and the short-retry counter here, not only in
    # post:hibernate — a cycle that never gets a post hook must not
    # leave an expired deadline behind for the next pre:suspend.
    disarm
    # Timestamps for abort detection in post:hibernate (see ABORT
    # DETECTION above). Written first: the pool drain below can take
    # seconds and all of it counts as in-kernel attempt time.
    printf '%s %s %s\n' "$(date +%s)" "$(now_uptime)" "$(now_mono)" > "$HIBSTATE_FILE"
    # Disable zswap for the image: new swapped-out pages then go
    # straight to the disk swapfile instead of growing the pool.
    # Pages ALREADY in the pool stay (fault-back is the only drain
    # short of swapoff, which the resume swapfile cannot take) —
    # they inflate the image and keep their swapfile slots reserved,
    # so a big pool narrows the heavy-session envelope (documented in
    # REPO_OVERVIEW). Best-effort: on a write failure, hibernate
    # anyway.
    if echo 0 > /sys/module/zswap/parameters/enabled; then
      log "zswap disabled for hibernate image"
    else
      log "WARNING: could not disable zswap - hibernating anyway; pool pages inflate the image and hold swapfile slots (heavy-session -ENOMEM abort risk)"
    fi
    ;;
  post:hibernate)
    # Unconditional re-enable: covers real resumes (the image restored
    # the pre-phase disabled state, so the write is needed) AND
    # in-place aborts (the disable never left this kernel). There is
    # no device to re-create — the whole old zram dance (settle sleep,
    # /proc/swaps polls, systemd-zram-setup restart, hot_add heal,
    # dev-zram0.swap poke; see the 2026-10-18/19 races in
    # REPO_OVERVIEW) has no zswap equivalent.
    if echo 1 > /sys/module/zswap/parameters/enabled; then
      log "zswap re-enabled after resume"
    else
      log "WARNING: could not re-enable zswap after resume - swap runs uncompressed until the next hook cycle or reboot"
    fi
    # Abort detection + proportional response. Two depths, from the
    # two observed aborts:
    #   shallow (2026-09-06 23:38): a USB device failed during
    #     freeze-phase device suspend, amdgpu never suspended, the
    #     machine ran all night afterwards without incident.
    #   deep (2026-09-06 01:26 incident): amdgpu DID suspend and was
    #     unwound — that state carries the TTM LRU corruption that
    #     oopsed 20 min later and hard-locked the machine (drm/amd
    #     #5470 class). Marker: "SMU is resuming" in the kernel log
    #     since the attempt started = amdgpu went down and came back.
    # Deep abort, unattended (lid closed, battery): reboot — the
    # documented mitigation, and a hard lock loses the session
    # anyway. Deep abort with the user present (lid open/AC): warn
    # loudly and stay up. Shallow abort unattended: re-suspend and
    # retry in 2h. On a clean resume none of this triggers.
    decision=""
    if [ -r "$HIBSTATE_FILE" ]; then
      read -r hib_epoch hib_uptime hib_mono < "$HIBSTATE_FILE"
      rm -f "$HIBSTATE_FILE"
      mono_now=$(now_mono)
      if [ -n "$mono_now" ] && [ -n "$hib_mono" ]; then
        # BOOTTIME−MONOTONIC divergence before vs after: a real
        # resume injects the powered-off interval into BOOTTIME only,
        # so the divergence grows by the off-duration; an in-place
        # abort advances both clocks equally. See ABORT DETECTION.
        off_grew=$(( ($(now_uptime) - mono_now) - (hib_uptime - hib_mono) ))
        up_grew=$(( $(now_uptime) - hib_uptime ))
        if [ "$off_grew" -gt "$RESUME_OFF_MIN" ]; then
          log "hibernate cycle completed (powered off ≈${off_grew}s)"
        else
          # No off-time = an abort, however fast (ABORT DETECTION).
          # Depth from the kernel log: "SMU is resuming" since the
          # attempt started means amdgpu went down and was unwound.
          if journalctl -k --no-pager --since "@$hib_epoch" 2>/dev/null | grep -q "SMU is resuming"; then
            decision=reboot
          else
            decision=resuspend
          fi
          log "no off-time after a ${up_grew}s hibernate attempt - aborted in-kernel, decision=$decision"
        fi
      else
        log "WARNING: monotonic clock unavailable — abort detection skipped"
      fi
    fi
    if [ -n "$decision" ]; then
      echo "$decision" > "$DECISION_FILE"
      if [ "$decision" = "reboot" ]; then
        log "hibernate aborted AFTER amdgpu suspend (TTM corruption risk): reboot pending"
        wall "yoga-s2h: hibernate aborted mid-GPU-suspend; rebooting to avoid amdgpu/TTM corruption (drm/amd #5470 class)" 2>/dev/null || true
      else
        log "hibernate aborted in-kernel (shallow unwind): re-suspend pending"
      fi
      if ! lid_open && ! on_ac; then
        if schedule_recheck; then
          log "abort response ($decision) deferred 15s"
        else
          log "WARNING: failed to schedule abort recheck"
        fi
      else
        log "lid open or on AC after aborted hibernate: leaving system awake"
      fi
    fi
    disarm
    # A completed cycle (or abort) clears leftover guard state too —
    # the next AC sleep re-arms the guard in pre:suspend.
    rm -f "$GUARD_FILE"
    ;;
esac
exit 0

