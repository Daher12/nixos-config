#!/usr/bin/env bash
# Stub harness for the yoga-wifi-resume-heal unit script (hosts/yoga/wifi-heal.nix):
# fake nmcli/systemctl/sleep/modprobe on PATH, ~1s per case, no root, no VM.
# RUN AFTER EVERY EDIT to that script — no flake check or VM test executes it,
# and three of its past bugs lived only in failure paths (connected-pattern
# 2026-10-28, `grep -c` death under `set -e` 2026-12-19, `set -e` exit with the
# radio left off 2026-12-19).
#
# Resolve the script under test (a bare `nix build <store path>` FAILS for a
# not-yet-realized path — build the unit installable, which realizes it):
#   X=$(nix eval --raw .#nixosConfigurations.yoga.config.systemd.services.yoga-wifi-resume-heal.serviceConfig.ExecStart)
#   nix build ".#nixosConfigurations.yoga.config.systemd.units.\"yoga-wifi-resume-heal.service\".unit" --no-link --print-out-paths
#   S="${X%/*/*}/bin/yoga-wifi-resume-heal-start"
#   tests/yoga-wifi-heal-harness.sh "$S" <case>
#
# usage: yoga-wifi-heal-harness.sh <unit-script> <case>   case: C1..C7, expected:
#   case  exit  radio     key output
#   C1    0     enabled   wifi connected after resume wait, no heal needed
#   C2    0     enabled   reconnected after radio cycle
#   C3    0     disabled  3x "warn: turning the wifi radio back on failed" +
#                         "wifi radio still off after restore - NetworkManager
#                         problem, no reload" (disabled = the stub NM cannot
#                         enable; the point is exit 0, 3 attempts, NO reload)
#   C4    0     enabled   "warn: switching the wifi radio off failed", then
#                         reconnected after radio cycle
#   C5    0     enabled   "deaf radio after resume - reloading iwlwifi",
#                         "reconnected after iwlwifi reload"; modprobe log:
#                         -r iwlmvm, -r iwlwifi, iwlwifi
#   C6    0     enabled   one "back on failed" warn, then "association problem,
#                         no reload"
#   C7    0     enabled   "wifi radio or networking disabled by user - not healing";
#                         nmcli log EMPTY (the gate reads the state file, not nmcli)
# Regression = the pre-fix bug signature: any case exiting 1, or C4/C6 ending
# with the radio disabled (script died under `set -e` between off and on).
set -u
S=$1
C=$2
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/kmod/lib/modules/$(uname -r)"
ST=$T/radio
CO=$T/connected
LOG=$T/nmcli.log
MODLOG=$T/modprobe.log
echo enabled > "$ST"
: > "$LOG"
: > "$MODLOG"
case "$C" in
  C1) touch "$CO" ;;
  C2) export HEAL_CONNECT_AFTER=1 ;;
  C3) export HEAL_FAIL_ON="1 2 3 4 5" ;;
  C4) export HEAL_FAIL_OFF=1 HEAL_CONNECT_AFTER=1 ;;
  C5) export HEAL_DEAF=1 HEAL_CONNECT_AFTER=2 ;;
  C6) export HEAL_FAIL_ON=1 ;;
  C7) export HEAL_NMSTATE="$T/nmstate"
      printf '[main]\nWirelessEnabled=false\n' > "$T/nmstate" ;;
  *) echo "unknown case $C" >&2; exit 99 ;;
esac
cat > "$T/bin/nmcli" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$LOG"
if [ "\$1 \$2" = "radio wifi" ]; then
  case "\$3" in
    off) echo disabled > "$ST"
         if [ -n "\${HEAL_FAIL_OFF:-}" ]; then echo off-failed >> "$LOG"; exit 1; fi
         exit 0 ;;
    on)  n=\$(( \$(cat "$T/on_calls" 2>/dev/null) + 1 ))
         echo \$n > "$T/on_calls"
         case " \${HEAL_FAIL_ON:-} " in
           *" \$n "*) echo on-failed >> "$LOG"; exit 1 ;;
         esac
         echo enabled > "$ST"
         if [ -n "\${HEAL_CONNECT_AFTER:-}" ] && [ "\$n" -ge "\$HEAL_CONNECT_AFTER" ]; then : > "$CO"; fi
         exit 0 ;;
  esac
fi
case "\$*" in
  "-t radio wifi") cat "$ST" ;;
  "-t -f GENERAL.STATE device show wlan0")
    if [ -e "$CO" ]; then echo "GENERAL.STATE:100 (connected)"; else echo "GENERAL.STATE:30 (disconnected)"; fi ;;
  "-t -f SSID device wifi list --rescan no") [ -z "\${HEAL_DEAF:-}" ] && echo Net1 ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/sleep"
printf '#!/usr/bin/env bash\nexit 3\n' > "$T/bin/systemctl"
printf '#!/usr/bin/env bash\necho "$*" >> "%s"\nexit 0\n' "$MODLOG" > "$T/bin/modprobe"
chmod +x "$T/bin"/*
PATH="$T/bin:$PATH" HEAL_MODPROBE="$T/bin/modprobe" HEAL_SYSMOD="$T/sysmod" HEAL_KMODDIR="$T/kmod" "$S" > "$T/out" 2>&1
rc=$?
echo "case=$C exit=$rc radio=$(cat "$ST")"
sed 's/^/  script: /' "$T/out"
echo "  nmcli log ($(wc -l < "$LOG") lines):"
sed 's/^/    /' "$LOG"
if [ -s "$MODLOG" ]; then
  echo "  modprobe log:"
  sed 's/^/    /' "$MODLOG"
fi
exit $rc
