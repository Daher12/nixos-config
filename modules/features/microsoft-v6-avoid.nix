# Workaround for a broken IPv6 transit path to Microsoft (Telekom, first
# seen 2026-12-16): packets >~1400 B are silently dropped on the path
# (size-graded pings: -s 1452 → 100 % loss, -s 1352 → 0 % loss; direction
# UNDETERMINED — a ping echo-reply is the same size as its request, so
# either leg could be the dropper). Modern TLS ClientHellos exceed 1400 B
# (post-quantum key shares) and server certificate chains certainly do, so
# "TCP connects, TLS hangs forever" follows either way, and the routes
# below are the fix regardless of direction. Marking the prefixes
# unreachable makes every client fail over to IPv4 instantly (all
# Microsoft endpoints have v4; measured equally fast — 0.07s vs ∞ TLS).
# Always-on beats probe-gating: the blackhole appears and disappears
# mid-session. No timer on purpose: these routes are device-less and, as
# far as we know, NetworkManager does not flush routes it did not create
# (untested premise — verify once post-switch: `sudo systemctl restart
# NetworkManager; ip -6 route show type unreachable`; if it ever fails,
# the symptom is simply the hang returning).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.features.microsoft-v6-avoid;
  # Single source of truth for the start/stop symmetry below.
  prefixes = [
    "2620:1ec::/36" # Azure Front Door — aadcdn.msauth.net
    "2603:1027:1::/48" # Azure AD gateway — login.microsoftonline.com (v6 TLS measured 4.1s, degraded)
  ];
in
{
  options.features.microsoft-v6-avoid = {
    enable = lib.mkEnableOption ''
      unreachable routes for Microsoft IPv6 prefixes with broken transit
      (large-packet blackhole on aadcdn.msauth.net / Azure AD) — clients use IPv4 instead
    '';
  };

  config = lib.mkIf cfg.enable {
    # RemainAfterExit with no timer is deliberate: nothing needs to re-run
    # the unit, a switch that changes the script restarts it, and preStop
    # makes "off" really mean off (disable/stop and script-changing
    # switches remove what the start applied).
    systemd.services.microsoft-v6-avoid = {
      description = "Mark broken Microsoft IPv6 prefixes unreachable (IPv4 fallback)";
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.iproute2 ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = lib.concatStringsSep "\n" (map (p: "ip -6 route replace unreachable ${p}") prefixes);
      preStop = lib.concatStringsSep "\n" (map (p: "ip -6 route del unreachable ${p} || true") prefixes);
    };
  };
}
