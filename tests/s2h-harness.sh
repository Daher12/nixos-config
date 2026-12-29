#!/usr/bin/env bash
# yoga-s2h sleep-hook simulation harness (runs INSIDE the test VM, as root).
#
# The hook is a state machine over /run files, sysfs/procfs power state and a
# handful of systemd tools. Simulating it without actually suspending needs:
#
#   * mount-namespace fakes for the inputs the hook reads:
#       /sys/class/power_supply/ADP0/online   (on_ac)
#       /sys/class/power_supply/BAT0/{status,capacity} (power_state/low-bat)
#       /sys/class/rtc/rtc0/wakealarm         (arm/clear RTC)
#       /proc/acpi/button/lid/LID0/state      (lid_open)
#       /proc/uptime                          (now_uptime / guard math)
#     These are bind-mounts of files under /tmp/s2h, so writes the hook
#     makes (wakealarm) persist for post-invocation asserts.
#   * shims for the tools it drives: the hook PREPENDS the real systemd and
#     util-linux store paths to PATH, so a PATH-based shim would be ignored —
#     instead the shims are bind-mounted OVER the real store binaries inside
#     the private namespace (systemctl, systemd-run, journalctl). The zswap
#     sysfs parameter stays real: the node boots with zswap.enabled=1
#     (features.zswap), so the pre:hibernate disable and the post:hibernate
#     re-enable exercise the genuine /sys/module/zswap/parameters/enabled;
#     failure injection binds a read-only-tmpfs copy over it.
#
# The scenario groups mirror the hook's policy generations: P/S/R/H/B were
# the 2026-10-19 two-window set (S4/S5 and R1/R2 since reworked), G covers
# the 2026-11-29 AC-loss guard, D the deferred-hibernate entry with its
# 2026-12-15 retry loop, Q the interrupted-hibernate rules of the same
# round (short retry, stale units, kept reboot decision).
set -u

HOOK=/etc/systemd/system-sleep/yoga-s2h
W=/tmp/s2h
M=$W/mode

PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
assert_contains() { # file needle desc
  if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else bad "$3 (missing '$2' in $1)"; fi
}
assert_eq() { # desc want got
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2' got '$3')"; fi
}
assert_file_val() { # desc file want
  assert_eq "$1" "$3" "$(cat "$2" 2>/dev/null || echo MISSING)"
}
assert_absent() { # desc file
  if [ ! -e "$2" ]; then ok "$1"; else bad "$1 ($2 still exists: $(cat "$2"))"; fi
}
assert_calls() { # desc regex
  if grep -qE -- "$2" "$W/calls.log" 2>/dev/null; then ok "$1"; else bad "$1 (no match for '$2' in calls.log)"; fi
}
assert_no_call() { # desc regex
  if grep -qE -- "$2" "$W/calls.log" 2>/dev/null; then bad "$1 (unexpected match for '$2')"; else ok "$1"; fi
}
assert_count() { # desc regex want — number of matching calls.log lines
  assert_eq "$1" "$3" "$(grep -cE -- "$2" "$W/calls.log" 2>/dev/null)"
}
assert_order() { # desc earlier-regex later-regex — first match of A before first match of B
  local a b
  a=$(grep -nE -- "$2" "$W/calls.log" 2>/dev/null | head -1 | cut -d: -f1)
  b=$(grep -nE -- "$3" "$W/calls.log" 2>/dev/null | head -1 | cut -d: -f1)
  if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then ok "$1"; else bad "$1 (line '$a' vs '$b')"; fi
}
# The hook must kill its systemd-inhibit holder on every exit path.
inhibit_released() { # desc
  local pid
  pid=$(cat "$W/inhibit.pid" 2>/dev/null) || pid=""
  if [ -n "$pid" ]; then
    # the orphaned `sleep` is reaped by init a moment after the kill
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.2
    done
  fi
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    bad "$1 (pid $pid still holds the lock)"
  else
    ok "$1"
  fi
}

reset_state() {
  rm -f /run/yoga-s2h-deadline /run/yoga-s2h-hibstate /run/yoga-s2h-decision /run/yoga-s2h-acguard /run/yoga-s2h-attempt /run/yoga-s2h-retries "$W/inhibit.pid"
  rm -rf "$M"; mkdir -p "$M"
  : > "$W/calls.log"
  : > "$W/hook.log"
  printf '0\n' > "$W/psu/ADP0/online"      # battery
  printf 'Mains\n' > "$W/psu/ADP0/type"
  printf 'Battery\n' > "$W/psu/BAT0/type"
  printf 'discharging\n' > "$W/psu/BAT0/status"
  printf '80\n' > "$W/psu/BAT0/capacity"
  printf 'state:   closed\n' > "$W/acpi/button/lid/LID0/state"
  printf '0\n' > "$W/rtc/rtc0/wakealarm"
  printf '10000.00 20000.00\n' > "$W/uptime"
}

# scenario knobs (call before run_hook)
set_ac()      { printf '%s\n' "$1" > "$W/psu/ADP0/online"; }
set_bat()     { printf '%s\n' "$1" > "$W/psu/BAT0/capacity"; }
set_lid()     { printf 'state:   %s\n' "$1" > "$W/acpi/button/lid/LID0/state"; }
set_uptime()  { printf '%s.00 %s.00\n' "$1" "$1" > "$W/uptime"; }
set_deadline_rel() { date +%s | awk -v s="$1" '{ print $1 + s }' > /run/yoga-s2h-deadline; }
set_guard_rel()    { date +%s | awk -v s="$1" '{ print $1 + s }' > /run/yoga-s2h-acguard; }
# guard in ~AC_GUARD..AC_GUARD+20s of now (hook ran moments ago)
guard_range_ok() {
  g=$(cat /run/yoga-s2h-acguard 2>/dev/null || echo 0)
  now=$(date +%s)
  [ "$((g - now))" -ge 43190 ] && [ "$((g - now))" -le 43220 ]
}

run_hook() { # phase action  — runs the real /etc hook under the namespace
  unshare --mount --propagation private bash "$W/ns-run.sh" "$2" \
    "$HOOK" "$1" "$2" > "$W/hook.log" 2>&1
}
run_hook_parked() { # phase action — HIBERNATE_ENABLED=0 sed-copy (parked mode)
  unshare --mount --propagation private bash "$W/ns-run.sh" "$2" \
    "$W/hook-parked" "$1" "$2" > "$W/hook.log" 2>&1
}
run_recheck() { # the transient unit path: $1=recheck, no SYSTEMD_SLEEP_ACTION
  unshare --mount --propagation private bash "$W/ns-run.sh" "" \
    "$HOOK" recheck > "$W/hook.log" 2>&1
}
# The retry loop runs with 3 tries / a 1s wait (S2H_HIB_TRIES / S2H_HIB_WAIT
# in the hook; 30 / 3 in production), so the give-up scenarios take ~2s.
run_deferred() { # the deferred hibernate path: $1=hibernate, no action
  env S2H_HIB_TRIES=3 S2H_HIB_WAIT=1 unshare --mount --propagation private bash "$W/ns-run.sh" "" \
    "$HOOK" hibernate > "$W/hook.log" 2>&1
}

echo "== s2h harness: setup =="
bash -n "$HOOK" && ok "hook passes bash -n" || bad "hook fails bash -n"
[ -x "$HOOK" ] && ok "hook is executable" || bad "hook not executable"

if [ ! -d /proc/acpi ]; then
  echo "HARNESS-ERROR: /proc/acpi missing in this kernel — lid faking impossible"
  exit 2
fi

# The node must boot with zswap enabled (features.zswap in the test VM):
# the pre/post:hibernate scenarios assert against the REAL parameter.
if [ ! -w /sys/module/zswap/parameters/enabled ]; then
  echo "HARNESS-ERROR: /sys/module/zswap/parameters/enabled missing or unwritable — boot the node with features.zswap"
  exit 2
fi

# --- one-time workspace: fake inputs, shims, namespace wrapper ------------
rm -rf "$W"
mkdir -p "$M" "$W/shims" "$W/psu/ADP0" "$W/psu/BAT0" "$W/rtc/rtc0" "$W/acpi/button/lid/LID0"

# Read-only-tmpfs copy of the parameter for failure injection: mounted ro
# AFTER populating, so writes through the ns-run bind fail with EROFS even
# as root.
mkdir -p "$W/ro"
mount -t tmpfs -o size=64k tmpfs "$W/ro"
echo N > "$W/ro/enabled"
mount -o remount,ro "$W/ro"

# systemctl shim: records every call; controlled verdicts for the two
# probes the hook makes, and the swap-on side effect for the post:hibernate
# heal path.
cat > "$W/shims/systemctl" <<'EOS'
#!/usr/bin/env bash
M=/tmp/s2h/mode
echo "systemctl $*" >> /tmp/s2h/calls.log
refuse() { # logind declines. flip-after-ask: the scenario moves one fake
  # input right after this (refused) ask, which exercises the loop's
  # cancel paths deterministically — a timed background writer raced the
  # slow first ask in the VM.
  case "$(cat "$M/flip-after-ask" 2>/dev/null)" in
    ac) printf '1\n' > /tmp/s2h/psu/ADP0/online ;;
    lid) printf 'state:   open\n' > /tmp/s2h/acpi/button/lid/LID0/state ;;
  esac
  exit 1
}
case "$1" in
  suspend)
    # suspend-refuse: logind declines the recheck's re-suspend.
    [ -f "$M/suspend-refuse" ] && exit 1
    exit 0
    ;;
  hibernate)
    # hib-fail-attempt: an attempt STARTED (the shim plays pre:hibernate
    # by consuming the attempt marker) and then failed — post:hibernate
    # answers this, not the retry loop. hib-refuse: logind refuses before
    # any hook runs, every time — the marker survives, the loop asks
    # again until it gives up. hib-refuse-n: refuses exactly n more times
    # (count file), then accepts.
    if [ -f "$M/hib-fail-attempt" ]; then
      rm -f /run/yoga-s2h-attempt
      exit 1
    fi
    if [ -f "$M/hib-refuse" ]; then
      refuse
    fi
    if [ -f "$M/hib-refuse-n" ]; then
      read -r n < "$M/hib-refuse-n"
      if [ "$n" -gt 0 ] 2>/dev/null; then
        echo $(( n - 1 )) > "$M/hib-refuse-n"
        refuse
      fi
    fi
    exit 0
    ;;
esac
exit 0
EOS

cat > "$W/shims/systemd-run" <<'EOS'
#!/usr/bin/env bash
echo "systemd-run $*" >> /tmp/s2h/calls.log
exit 0
EOS

# journalctl shim: deterministic monotonic clock (now_mono -> 1234) and an
# opt-in "SMU is resuming" kernel marker for the deep-abort branch.
cat > "$W/shims/journalctl" <<'EOS'
#!/usr/bin/env bash
M=/tmp/s2h/mode
if [[ "$*" == *"-k"* ]]; then
  [ -f "$M/smu" ] && echo "kernel: [   12.100000] amdgpu: SMU is resuming..."
  exit 0
fi
[ -f "$M/mono-empty" ] && exit 0
echo "[ 1234.567890] boot message"
exit 0
EOS

# systemd-inhibit shim: plays logind's lock registry. A hold call
# (--mode=block sleep N) records its pid and sleeps like the real wrapper
# would; `--list` reports the lock only while that pid is alive — so the
# hook's confirmation wait and its release-on-exit are both observable.
cat > "$W/shims/systemd-inhibit" <<'EOS'
#!/usr/bin/env bash
W=/tmp/s2h
echo "systemd-inhibit $*" >> "$W/calls.log"
case " $* " in
  *" --list "*)
    if [ -f "$W/inhibit.pid" ] && kill -0 "$(cat "$W/inhibit.pid")" 2>/dev/null; then
      echo "yoga-s2h 0 root 999 systemd-inhibit handle-lid-switch deferred hibernate in progress block"
    fi
    exit 0
    ;;
  *" --mode=block sleep "*)
    echo $$ > "$W/inhibit.pid"
    sleep 60
    exit 0
    ;;
esac
exit 1
EOS
chmod +x "$W/shims/"*

# Namespace wrapper: private mounts, shims bound OVER the real systemd
# store binaries (the hook prepends that bin dir to PATH, so a PATH entry
# earlier/later cannot shadow them), fake sysfs/procfs inputs bound in
# (binds, so hook writes — the RTC wakealarm — persist for asserts).
cat > "$W/ns-run.sh" <<'EON'
#!/usr/bin/env bash
set -eu
W=/tmp/s2h
ACTION="$1"; shift
SYSDBIN=$(dirname "$(readlink -f "$(command -v systemctl)")")
for tool in systemctl systemd-run journalctl systemd-inhibit; do
  mount --bind "$W/shims/$tool" "$SYSDBIN/$tool"
done
mount --bind "$W/psu" /sys/class/power_supply
mount --bind "$W/rtc" /sys/class/rtc
mount --bind "$W/acpi" /proc/acpi
mount --bind "$W/uptime" /proc/uptime
# Failure injection for the zswap sysfs writes (H2/B2b): a mode-gated
# bind of a read-only-tmpfs file over the parameter — writes fail with
# EROFS even for root. Without the mode file the hook writes the real
# sysfs parameter.
if [ -f "$W/mode/zswap-ro" ]; then
  mount --bind "$W/ro/enabled" /sys/module/zswap/parameters/enabled
fi
if [ -n "$ACTION" ]; then
  exec env SYSTEMD_SLEEP_ACTION="$ACTION" "$@"
fi
exec "$@"
EON
chmod +x "$W/ns-run.sh"

# Parked-mode copy of the hook (only the HIBERNATE_ENABLED flag differs) —
# must be created after the workspace above exists.
sed -E 's/^[[:space:]]*HIBERNATE_ENABLED=1/    HIBERNATE_ENABLED=0/' "$HOOK" > "$W/hook-parked"
chmod +x "$W/hook-parked"
grep -q 'HIBERNATE_ENABLED=0' "$W/hook-parked" \
  && ok "parked hook copy created" || bad "parked hook copy not patched"

# ---------------------------------------------------------------------------
echo "== pre:suspend =="
reset_state
set_ac 1
run_hook pre suspend
assert_absent "P1 AC suspend arms no deadline" /run/yoga-s2h-deadline
if guard_range_ok; then ok "P1 AC suspend arms AC guard ~12h out"; else bad "P1 guard off ($(cat /run/yoga-s2h-acguard 2>/dev/null || echo missing))"; fi
assert_file_val "P1 wakealarm armed to guard" "$W/rtc/rtc0/wakealarm" "$(cat /run/yoga-s2h-acguard)"
assert_contains "$W/hook.log" "AC check at" "P1 logs AC check"
assert_contains "$W/hook.log" "ac=1" "P1 logs raw AC reading"

reset_state
echo 9999999999 > /run/yoga-s2h-acguard   # stale guard must not survive
now=$(date +%s)
run_hook pre suspend
got=$(cat /run/yoga-s2h-deadline)
if [ "$((got - now))" -ge 7195 ] && [ "$((got - now))" -le 7205 ]; then
  ok "P2 battery suspend arms now+2h deadline"
else
  bad "P2 deadline off (got $got, now $now)"
fi
assert_file_val "P2 wakealarm armed to deadline" "$W/rtc/rtc0/wakealarm" "$got"
assert_absent "P2 battery suspend clears stale guard" /run/yoga-s2h-acguard
assert_contains "$W/hook.log" "suspend on battery" "P2 logs battery suspend"
assert_contains "$W/hook.log" "bat=discharging/80%" "P2 logs raw battery reading"

reset_state
pending=$(date +%s | awk '{ print $1 + 3000 }')
echo "$pending" > /run/yoga-s2h-deadline
run_hook pre suspend
assert_file_val "P3 spurious-wake path keeps pending deadline" /run/yoga-s2h-deadline "$pending"
assert_contains "$W/hook.log" "keeping pending hibernate deadline" "P3 logs keep-deadline"

reset_state
run_hook_parked pre suspend
assert_absent "P4 parked mode arms nothing" /run/yoga-s2h-deadline
assert_absent "P4 parked mode arms no guard" /run/yoga-s2h-acguard
assert_contains "$W/hook.log" "hibernate parked, no RTC timer" "P4 logs parked"

# ---------------------------------------------------------------------------
echo "== post:suspend =="
reset_state
set_lid open
echo 2 > /run/yoga-s2h-acguard   # any leftover guard must go on manual wake
set_deadline_rel 600
run_hook post suspend
assert_absent "S1 manual wake clears deadline" /run/yoga-s2h-deadline
assert_absent "S1 manual wake clears leftover guard" /run/yoga-s2h-acguard
assert_file_val "S1 manual wake clears wakealarm" "$W/rtc/rtc0/wakealarm" 0
assert_contains "$W/hook.log" "manual wake" "S1 logs manual wake"
assert_contains "$W/hook.log" "irq=" "S1 logs wakeup irq"

reset_state
set_deadline_rel 600
run_hook post suspend
[ -f /run/yoga-s2h-deadline ] && ok "S2 spurious wake keeps deadline" || bad "S2 deadline lost"
assert_file_val "S2 spurious wake clears wakealarm" "$W/rtc/rtc0/wakealarm" 0
assert_contains "$W/hook.log" "spurious wake" "S2 logs spurious wake"

# S3a/S3b: AC at the deadline wins whatever the lid says
reset_state
set_ac 1
set_lid open
set_deadline_rel 30
run_hook post suspend
assert_absent "S3a AC-at-deadline clears state (lid open)" /run/yoga-s2h-deadline
assert_contains "$W/hook.log" "on AC: staying awake" "S3a logs AC stay-awake (lid open — AC wins)"

reset_state
set_ac 1
set_deadline_rel 30
run_hook post suspend
assert_absent "S3b AC-at-deadline clears state (lid closed)" /run/yoga-s2h-deadline
assert_contains "$W/hook.log" "on AC: staying awake" "S3b logs AC stay-awake (lid closed — AC wins)"
assert_no_call "S3b never schedules a hibernate" "unit=yoga-s2h-hibernate"

# S4/S5: single-deadline policy — hibernate at the first deadline,
# whatever the lid says. The deadline must SURVIVE the scheduling
# (2026-12-15: post:suspend deleted it before the hibernate ran, so a
# pre-empted window silently became a fresh 2h).
reset_state
set_lid open
set_deadline_rel 30
run_hook post suspend
[ -f /run/yoga-s2h-deadline ] && ok "S4 keeps the deadline until the entry acts (lid open)" || bad "S4 deadline deleted before the hibernate ran"
assert_file_val "S4 records hibernate marker" /run/yoga-s2h-decision hibernate
assert_calls "S4 starts the hibernate unit at once (no timer)" "unit=yoga-s2h-hibernate.*yoga-s2h hibernate$"
assert_no_call "S4 no --on-active timer on the hibernate unit" "unit=yoga-s2h-hibernate.*on-active"
assert_contains "$W/hook.log" "suspend deadline reached: hibernating" "S4 logs deadline hibernate (lid open)"
assert_contains "$W/hook.log" "lid=open" "S4 logs raw lid reading"

reset_state
set_deadline_rel 30
run_hook post suspend
assert_file_val "S5 records hibernate marker" /run/yoga-s2h-decision hibernate
assert_calls "S5 starts the hibernate unit at once (no timer)" "unit=yoga-s2h-hibernate.*yoga-s2h hibernate$"
[ -f /run/yoga-s2h-deadline ] && ok "S5 keeps the deadline until the entry acts (lid closed)" || bad "S5 deadline deleted before the hibernate ran"
assert_contains "$W/hook.log" "suspend deadline reached: hibernating" "S5 logs deadline hibernate (lid closed)"

# S6/S7: parked mode distinguishes the two lid states only in the log
reset_state
set_lid open
set_deadline_rel 30
run_hook_parked post suspend
assert_no_call "S6 parked open-lid schedules nothing" "systemd-run"
assert_contains "$W/hook.log" "staying awake until the next idle suspend" "S6 logs parked stay-awake"

reset_state
set_deadline_rel 30
run_hook_parked post suspend
assert_no_call "S7 parked deadline schedules nothing" "systemd-run"
assert_contains "$W/hook.log" "re-suspending" "S7 logs parked re-suspend"

# ---------------------------------------------------------------------------
echo "== AC-loss guard (G) =="
# G1: guard fired, still on AC → re-arm next check-in + recheck re-suspend
reset_state
set_ac 1
set_guard_rel -30
run_hook post suspend
if guard_range_ok; then ok "G1 guard re-armed ~12h out"; else bad "G1 guard re-arm off ($(cat /run/yoga-s2h-acguard 2>/dev/null || echo missing))"; fi
assert_file_val "G1 records ac-guard decision" /run/yoga-s2h-decision ac-guard
assert_calls "G1 schedules 15s recheck" "unit=yoga-s2h-recheck.*on-active=15s"
assert_calls "G1 recheck timer has AccuracySec=1s" "^systemd-run --collect --unit=yoga-s2h-recheck --on-active=15s --timer-property=AccuracySec=1s -- /etc/systemd/system-sleep/yoga-s2h recheck$"
assert_contains "$W/hook.log" "still on AC" "G1 logs still-on-AC"

# G2: guard fired, on battery at 80% → AC lost, window opens via recheck
reset_state
set_bat 80
set_guard_rel -30
run_hook post suspend
assert_absent "G2 guard consumed" /run/yoga-s2h-acguard
assert_file_val "G2 records ac-guard decision" /run/yoga-s2h-decision ac-guard
assert_no_call "G2 does not hibernate at 80%" "unit=yoga-s2h-hibernate"
assert_calls "G2 schedules 15s recheck" "unit=yoga-s2h-recheck.*on-active=15s"
assert_contains "$W/hook.log" "AC lost during sleep" "G2 logs AC lost"

# G3: guard fired, on battery at 20% → hibernate immediately
reset_state
set_bat 20
set_guard_rel -30
run_hook post suspend
assert_absent "G3 guard consumed" /run/yoga-s2h-acguard
assert_file_val "G3 records hibernate marker" /run/yoga-s2h-decision hibernate
assert_calls "G3 defers hibernate at low battery" "unit=yoga-s2h-hibernate.*yoga-s2h hibernate$"
assert_contains "$W/hook.log" "hibernating" "G3 logs low-battery hibernate"
[ -f /run/yoga-s2h-deadline ] && ok "G3 stamps a deadline for the short-retry rule" || bad "G3 no deadline stamped"

# G4: manual wake well before the guard → guard cleared, nothing scheduled
reset_state
set_ac 1
set_guard_rel 600
run_hook post suspend
assert_absent "G4 guard cleared on manual wake" /run/yoga-s2h-acguard
assert_no_call "G4 schedules nothing" "systemd-run"
assert_contains "$W/hook.log" "guard cleared" "G4 logs guard cleared"

# G5: parked + guard fired on low battery → re-suspend, never hibernate
reset_state
set_bat 20
set_guard_rel -30
run_hook_parked post suspend
assert_no_call "G5 parked schedules no hibernate" "unit=yoga-s2h-hibernate"
assert_file_val "G5 parked records ac-guard" /run/yoga-s2h-decision ac-guard
assert_calls "G5 parked schedules recheck" "unit=yoga-s2h-recheck.*on-active=15s"

# G6: early wake on battery, lid closed = spurious → window opens (no
# idle wait, no dependence on logind's holdoff)
reset_state
set_guard_rel 600
run_hook post suspend
assert_absent "G6 guard consumed" /run/yoga-s2h-acguard
assert_file_val "G6 records ac-guard decision" /run/yoga-s2h-decision ac-guard
assert_calls "G6 schedules 15s recheck" "unit=yoga-s2h-recheck.*on-active=15s"
assert_contains "$W/hook.log" "AC lost during sleep" "G6 logs AC lost on early wake"

# G7: early wake on battery with the lid OPEN = the user: guard cleared,
# stay awake (the later idle suspend opens a normal window)
reset_state
set_lid open
set_guard_rel 600
run_hook post suspend
assert_absent "G7 guard cleared on open-lid early wake" /run/yoga-s2h-acguard
assert_no_call "G7 schedules nothing" "systemd-run"
assert_contains "$W/hook.log" "guard cleared" "G7 logs guard cleared"

# ---------------------------------------------------------------------------
echo "== recheck (transient unit path) =="
reset_state
echo ac-guard > /run/yoga-s2h-decision
run_recheck
assert_calls "R1 ac-guard recheck re-suspends" "^systemctl suspend$"
assert_contains "$W/hook.log" "ac-guard recheck: re-suspending" "R1 logs re-suspend"

# R2: an AC sleep is nearly always an idle suspend with the lid OPEN —
# the recheck must still go back to sleep (lid state is not "user here")
reset_state
echo ac-guard > /run/yoga-s2h-decision
set_lid open
run_recheck
assert_calls "R2 ac-guard recheck re-suspends with the lid open too" "^systemctl suspend$"
assert_contains "$W/hook.log" "ac-guard recheck: re-suspending" "R2 logs re-suspend (lid open)"

reset_state
echo reboot > /run/yoga-s2h-decision
run_recheck
assert_calls "R3 deep-abort recheck reboots" "systemctl reboot"

reset_state
echo resuspend > /run/yoga-s2h-decision
run_recheck
assert_calls "R4 shallow-abort recheck re-suspends" "systemctl suspend"

reset_state
echo reboot > /run/yoga-s2h-decision
set_lid open
run_recheck
assert_no_call "R5 lid open drops reboot decision" "systemctl reboot"
assert_contains "$W/hook.log" "lid is open, staying awake" "R5 logs lid-open stay-awake"

reset_state
run_recheck
assert_no_call "R6 no decision is a no-op" "systemctl"

# R7: a hibernate marker belongs to the deferred-hibernate timer — the
# recheck must neither act on it nor consume it
reset_state
echo hibernate > /run/yoga-s2h-decision
run_recheck
assert_no_call "R7 recheck leaves a hibernate marker alone" "systemctl"
assert_file_val "R7 hibernate marker preserved" /run/yoga-s2h-decision hibernate

# ---------------------------------------------------------------------------
echo "== deferred hibernate entry (D) =="
reset_state
set_deadline_rel -30
echo hibernate > /run/yoga-s2h-decision
run_deferred
assert_calls "D1 executes hibernate on battery" "^systemctl hibernate$"
assert_absent "D1 marker consumed" /run/yoga-s2h-decision
assert_contains "$W/hook.log" "deferred hibernate: executing" "D1 logs execution"
assert_contains "$W/hook.log" "lid inhibitor true" "D1 confirms the lid inhibitor first"
assert_order "D1 takes the inhibitor before asking logind" \
  "systemd-inhibit --what=handle-lid-switch --who=yoga-s2h .*--mode=block sleep" \
  "^systemctl hibernate$"
assert_calls "D1 checks the lock registry" "^systemd-inhibit --list --no-pager$"
[ -f /run/yoga-s2h-deadline ] && ok "D1 deadline left for pre:hibernate to clear" || bad "D1 deadline lost before the hibernate"
inhibit_released "D1 releases the inhibitor when done"

reset_state
set_ac 1
set_deadline_rel 600
echo hibernate > /run/yoga-s2h-decision
run_deferred
assert_no_call "D2 AC at fire time cancels hibernate" "^systemctl hibernate$"
assert_no_call "D2 no inhibitor taken on AC" "systemd-inhibit"
assert_absent "D2 marker consumed" /run/yoga-s2h-decision
assert_absent "D2 AC cancel disarms the deadline" /run/yoga-s2h-deadline
assert_contains "$W/hook.log" "cancelled" "D2 logs cancel"

reset_state
run_deferred
assert_no_call "D3 no marker is a no-op" "systemctl"
assert_contains "$W/hook.log" "without hook marker" "D3 logs ignore"

# D4: logind REFUSES every time (marker survives the shim's fake
# attempt), lid closed, on battery → the loop gives up after its tries:
# WARNING, deadline disarmed (pre:suspend opens a fresh 2h window), and
# the re-suspend deferred 15s via the shared recheck unit — never a
# direct suspend (seconds after the RTC wake it would freeze
# yoga-wifi-resume-heal mid-wait → premature radio cycle).
reset_state
set_deadline_rel -30
echo hibernate > /run/yoga-s2h-decision
touch "$M/hib-refuse"
run_deferred
assert_count "D4 asked logind 3 times, then gave up" "^systemctl hibernate$" 3
assert_contains "$W/hook.log" "attempt 2/3 refused" "D4 logs the refusals"
assert_contains "$W/hook.log" "refused 3 times - giving up" "D4 logs give-up"
assert_absent "D4 give-up disarms the deadline" /run/yoga-s2h-deadline
assert_calls "D4 defers re-suspend 15s via recheck" "unit=yoga-s2h-recheck.*on-active=15s"
assert_calls "D4 recheck timer has AccuracySec=1s" "^systemd-run --collect --unit=yoga-s2h-recheck --on-active=15s --timer-property=AccuracySec=1s -- /etc/systemd/system-sleep/yoga-s2h recheck$"
assert_file_val "D4 records resuspend decision" /run/yoga-s2h-decision resuspend
assert_no_call "D4 no direct suspend (wifi-heal race)" "^systemctl suspend$"
[ ! -e /run/yoga-s2h-attempt ] && ok "D4 attempt marker consumed" || bad "D4 marker left behind"
assert_contains "$W/hook.log" "lid inhibitor true" "D4 confirmed the lid inhibitor before asking"
inhibit_released "D4 releases the inhibitor on give-up"

# D5: refusal with the lid OPEN at entry: the deadline policy hibernates
# whatever the lid says, so the loop still asks — and on give-up the user
# may be present: nothing scheduled, system left awake
reset_state
set_deadline_rel -30
set_lid open
echo hibernate > /run/yoga-s2h-decision
touch "$M/hib-refuse"
run_deferred
assert_count "D5 asks with the lid open too" "^systemctl hibernate$" 3
assert_no_call "D5 lid open: no re-suspend" "^systemctl suspend$"
assert_no_call "D5 lid open: nothing scheduled" "systemd-run"
assert_contains "$W/hook.log" "lid open or on AC, leaving system awake" "D5 logs stay-awake on open lid"
assert_absent "D5 give-up disarms the deadline" /run/yoga-s2h-deadline

# D6: AC appears mid-loop (the systemctl shim flips the psu fake right
# after the first, refused ask) → cancelled before the second ask and
# awake for good: this script must never hibernate or re-suspend on AC.
reset_state
set_deadline_rel -30
echo hibernate > /run/yoga-s2h-decision
touch "$M/hib-refuse"
echo ac > "$M/flip-after-ask"
run_deferred
assert_count "D6 AC flip stops the loop after one ask" "^systemctl hibernate$" 1
assert_contains "$W/hook.log" "cancelled: on AC during the retry loop" "D6 logs the AC cancel"
assert_no_call "D6 nothing scheduled on AC" "systemd-run"
assert_absent "D6 AC cancel disarms the deadline" /run/yoga-s2h-deadline
assert_absent "D6 marker consumed" /run/yoga-s2h-decision
inhibit_released "D6 releases the inhibitor on cancel"

# D7: a REAL attempt that fails (shim consumes the marker) → the loop
# must stay out of the way; post:hibernate answers (deep abort ⇒ reboot,
# shallow ⇒ re-suspend) and owns the deadline.
reset_state
set_deadline_rel -30
echo hibernate > /run/yoga-s2h-decision
touch "$M/hib-fail-attempt"
run_deferred
assert_count "D7 failing attempt made exactly once" "^systemctl hibernate$" 1
assert_no_call "D7 no blind re-suspend after a real attempt" "^systemctl suspend$"
assert_no_call "D7 no refusal recheck after a real attempt" "systemd-run"
assert_absent "D7 marker consumed by the attempt" /run/yoga-s2h-attempt
if grep -qF "refused" "$W/hook.log"; then
  bad "D7 loop misfired on a real attempt"
else
  ok "D7 no 'refused' log after a real attempt"
fi
[ -f /run/yoga-s2h-deadline ] && ok "D7 deadline left to post:hibernate" || bad "D7 deadline touched by the loop"
inhibit_released "D7 releases the inhibitor after a real attempt"

# D8: scheduling starts the unit AT ONCE (no --on-active timer: it froze
# with the machine when logind re-suspended right after the RTC wake, and
# blocked the next window with "already loaded"), after stopping a stale
# instance of it.
reset_state
set_deadline_rel -30
run_hook post suspend
assert_order "D8 stops a stale hibernate unit before starting a new one" \
  "^systemctl stop yoga-s2h-hibernate.service$" \
  "^systemd-run --collect --unit=yoga-s2h-hibernate -- /etc/systemd/system-sleep/yoga-s2h hibernate$"
assert_no_call "D8 no --on-active timer on the hibernate unit" "unit=yoga-s2h-hibernate.*on-active"

# D9: refused twice, third ask accepted → no give-up, nothing scheduled;
# the deadline waits for pre:hibernate
reset_state
set_deadline_rel -30
echo hibernate > /run/yoga-s2h-decision
echo 2 > "$M/hib-refuse-n"
run_deferred
assert_count "D9 third ask is accepted" "^systemctl hibernate$" 3
assert_contains "$W/hook.log" "attempt 2/3 refused" "D9 logs both refusals"
if grep -qF "giving up" "$W/hook.log"; then
  bad "D9 gave up on an accepted request"
else
  ok "D9 no give-up after acceptance"
fi
assert_absent "D9 marker consumed" /run/yoga-s2h-decision
assert_no_call "D9 nothing scheduled after success" "systemd-run"
[ -f /run/yoga-s2h-deadline ] && ok "D9 deadline left for pre:hibernate to clear" || bad "D9 deadline lost before the hibernate"
inhibit_released "D9 releases the inhibitor when done"

# D10: the lid opens mid-loop (shim flips the lid fake right after the
# first, refused ask) — that is the user: cancelled, awake, nothing
# scheduled
reset_state
set_deadline_rel -30
echo hibernate > /run/yoga-s2h-decision
touch "$M/hib-refuse"
echo lid > "$M/flip-after-ask"
run_deferred
assert_count "D10 lid opening stops the loop after one ask" "^systemctl hibernate$" 1
assert_contains "$W/hook.log" "cancelled: lid opened during the retry loop" "D10 logs the lid cancel"
assert_no_call "D10 nothing scheduled" "systemd-run"
assert_absent "D10 marker consumed" /run/yoga-s2h-decision
inhibit_released "D10 releases the inhibitor on cancel"

# ---------------------------------------------------------------------------
echo "== interrupted hibernate (Q) =="
# Q1: expired deadline + battery + lid closed at pre:suspend = the deferred
# hibernate was cut short by a suspend → 120s retry, counted
reset_state
set_deadline_rel -30
run_hook pre suspend
q_now=$(date +%s)
q_dl=$(cat /run/yoga-s2h-deadline)
if [ "$((q_dl - q_now))" -ge 115 ] && [ "$((q_dl - q_now))" -le 125 ]; then
  ok "Q1 expired deadline earns a 120s retry"
else
  bad "Q1 retry off (got $q_dl, now $q_now)"
fi
assert_file_val "Q1 retry counted" /run/yoga-s2h-retries 1
assert_file_val "Q1 wakealarm armed to the retry" "$W/rtc/rtc0/wakealarm" "$q_dl"
assert_contains "$W/hook.log" "short retry #1/3" "Q1 logs the short retry"

# Q2: the third short retry is still short; the fourth falls back to a
# fresh 2h window and resets the counter
reset_state
echo 2 > /run/yoga-s2h-retries
set_deadline_rel -30
run_hook pre suspend
assert_file_val "Q2 third short retry counted" /run/yoga-s2h-retries 3
assert_contains "$W/hook.log" "short retry #3/3" "Q2 logs the third short retry"

reset_state
echo 3 > /run/yoga-s2h-retries
set_deadline_rel -30
run_hook pre suspend
q_now=$(date +%s)
q_dl=$(cat /run/yoga-s2h-deadline)
if [ "$((q_dl - q_now))" -ge 7195 ] && [ "$((q_dl - q_now))" -le 7205 ]; then
  ok "Q2 fourth interruption opens a fresh 2h window"
else
  bad "Q2 window off (got $q_dl, now $q_now)"
fi
assert_absent "Q2 counter reset" /run/yoga-s2h-retries
assert_contains "$W/hook.log" "fresh window" "Q2 logs the fallback"

# Q3: disarm (manual wake, AC, give-up, pre:hibernate) resets the counter
reset_state
echo 2 > /run/yoga-s2h-retries
set_deadline_rel 600
set_lid open
run_hook post suspend
assert_absent "Q3 manual wake resets the retry counter" /run/yoga-s2h-retries

# Q4: pre:suspend stops frozen transient units (hibernate + recheck) and
# drops their stale decision — but NEVER a pending reboot: the deep-abort
# response must survive any number of suspends, and its recheck unit is
# what executes it.
reset_state
set_deadline_rel -30
echo resuspend > /run/yoga-s2h-decision
run_hook pre suspend
assert_calls "Q4 stale recheck unit stopped" "^systemctl stop --no-block yoga-s2h-recheck.timer yoga-s2h-recheck.service$"
assert_calls "Q4 stale hibernate unit stopped" "^systemctl stop --no-block yoga-s2h-hibernate.timer yoga-s2h-hibernate.service$"
assert_absent "Q4 stale resuspend decision dropped" /run/yoga-s2h-decision

reset_state
set_deadline_rel -30
echo reboot > /run/yoga-s2h-decision
run_hook pre suspend
assert_no_call "Q4 reboot recheck unit left armed" "stop.*yoga-s2h-recheck"
assert_file_val "Q4 pending reboot decision kept" /run/yoga-s2h-decision reboot
assert_calls "Q4 stale hibernate unit stopped even with a reboot pending" "stop --no-block yoga-s2h-hibernate"

# Q5: logind refuses the recheck's re-suspend (2026-12-15 16:30: lost in
# silence) → a WARNING in the journal
reset_state
echo resuspend > /run/yoga-s2h-decision
touch "$M/suspend-refuse"
run_recheck
assert_contains "$W/hook.log" "WARNING: re-suspend refused" "Q5 logs a refused re-suspend"

# ---------------------------------------------------------------------------
echo "== pre:hibernate =="
# Real sysfs zswap parameter: the hook's disable must actually run.
reset_state
run_hook pre hibernate
assert_contains "$W/hook.log" "zswap disabled for hibernate image" "H1 zswap disabled logged"
grep -q '^N$' /sys/module/zswap/parameters/enabled \
  && ok "H1 zswap actually disabled in sysfs" \
  || bad "H1 sysfs enabled=$(cat /sys/module/zswap/parameters/enabled 2>/dev/null)"
if read -r h_ep h_up h_mono < /run/yoga-s2h-hibstate 2>/dev/null && [ -n "$h_mono" ]; then
  ok "H1 hibstate stamped with 3 fields"
else
  bad "H1 hibstate missing/incomplete: $(cat /run/yoga-s2h-hibstate 2>/dev/null)"
fi

# H1b: a leftover attempt marker (previous refusal recovery) must be
# consumed by a fresh attempt.
reset_state
touch /run/yoga-s2h-attempt
run_hook pre hibernate
[ ! -e /run/yoga-s2h-attempt ] && ok "H1b pre:hibernate consumes leftover attempt marker" || bad "H1b attempt marker survived pre:hibernate"

# H3: the deadline and the short-retry counter end at pre:hibernate —
# automated and manual hibernates alike
reset_state
set_deadline_rel 600
echo 2 > /run/yoga-s2h-retries
run_hook pre hibernate
assert_absent "H3 pre:hibernate clears the deadline" /run/yoga-s2h-deadline
assert_absent "H3 pre:hibernate resets the retry counter" /run/yoga-s2h-retries

# H2: write failure (ro bind) → loud WARNING, hibstate still stamped
reset_state
touch "$M/zswap-ro"
run_hook pre hibernate
assert_contains "$W/hook.log" "could not disable zswap" "H2 warns on failed zswap disable"
[ -f /run/yoga-s2h-hibstate ] && ok "H2 hibstate still stamped" || bad "H2 hibstate missing"

# ---------------------------------------------------------------------------
echo "== post:hibernate =="
# journalctl shim pins now_mono=1234; fake uptime drives the math:
#   off_grew = (up - 1234) - (hib_up - hib_mono), up_grew = up - hib_up
# B1: unconditional re-enable, covering BOTH former zram branches at once
# (resume with zswap still on, and the heal path).
reset_state
echo 0 > /sys/module/zswap/parameters/enabled   # simulate the pre-phase disable
run_hook post hibernate
assert_contains "$W/hook.log" "zswap re-enabled after resume" "B1 re-enables zswap"
grep -q '^Y$' /sys/module/zswap/parameters/enabled \
  && ok "B1 zswap actually re-enabled in sysfs" \
  || bad "B1 sysfs enabled=$(cat /sys/module/zswap/parameters/enabled 2>/dev/null)"
assert_no_call "B1 does not touch the zram setup unit" "systemd-zram-setup"

# B2b: write failure (ro bind) → loud WARNING, no crash
reset_state
touch "$M/zswap-ro"
run_hook post hibernate
assert_contains "$W/hook.log" "could not re-enable zswap" "B2b survives a failing re-enable"

# B3: real resume — off_grew 266s (up 2000, mono 1234, hib up 1000 mono 500)
reset_state
printf '1700000000 1000 500\n' > /run/yoga-s2h-hibstate
set_uptime 2000
run_hook post hibernate
assert_contains "$W/hook.log" "hibernate cycle completed" "B3 classifies real resume"

# B4: deep abort — off_grew 0, up_grew 734, SMU marker present
reset_state
printf '1700000000 1000 500\n' > /run/yoga-s2h-hibstate
set_uptime 1734
touch "$M/smu"
run_hook post hibernate
assert_file_val "B4 SMU abort decides reboot" /run/yoga-s2h-decision reboot
assert_calls "B4 defers reboot recheck 15s" "unit=yoga-s2h-recheck.*on-active=15s"
assert_contains "$W/hook.log" "reboot pending" "B4 logs reboot pending"

# B5: shallow abort — no SMU marker
reset_state
printf '1700000000 1000 500\n' > /run/yoga-s2h-hibstate
set_uptime 1734
run_hook post hibernate
assert_file_val "B5 shallow abort decides resuspend" /run/yoga-s2h-decision resuspend
assert_contains "$W/hook.log" "shallow unwind" "B5 logs shallow abort"

# B6a: FAST shallow abort — off_grew 0, up_grew 5 (under the old 30s gate)
reset_state
printf '1700000000 1000 500\n' > /run/yoga-s2h-hibstate
set_uptime 1005
run_hook post hibernate
assert_file_val "B6a fast shallow abort decides resuspend" /run/yoga-s2h-decision resuspend
assert_contains "$W/hook.log" "no off-time after a 5s hibernate attempt" "B6a logs the attempt length"
assert_contains "$W/hook.log" "shallow unwind" "B6a logs shallow abort"
assert_calls "B6a defers re-suspend 15s" "unit=yoga-s2h-recheck.*on-active=15s"

# B6b: FAST deep abort — same clocks, SMU marker present
reset_state
printf '1700000000 1000 500\n' > /run/yoga-s2h-hibstate
set_uptime 1005
touch "$M/smu"
run_hook post hibernate
assert_file_val "B6b fast deep abort decides reboot" /run/yoga-s2h-decision reboot
assert_contains "$W/hook.log" "reboot pending" "B6b logs reboot pending"

# B7: monotonic unavailable
reset_state
printf '1700000000 1000 500\n' > /run/yoga-s2h-hibstate
set_uptime 1734
touch "$M/mono-empty"
run_hook post hibernate
assert_contains "$W/hook.log" "abort detection skipped" "B7 skips detection without monotonic clock"

# B8: post:hibernate clears leftover guard state
reset_state
echo 123 > /run/yoga-s2h-acguard
run_hook post hibernate
assert_absent "B8 post:hibernate clears guard file" /run/yoga-s2h-acguard

echo "S2H-HARNESS: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
