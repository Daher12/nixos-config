# Local Click'n'Load 2 (CNL2) decryptor — the no-JDownloader, no-extension
# replacement for the former Brave "CNL Decryptor" extension (removed from
# home/browsers.nix). Socket-activated: cnl2.socket owns 127.0.0.1:<port> +
# [::1]:<port> for the graphical session; cnl2.service materializes on the
# first request (zero idle RAM — yoga runs no other resident python) and
# exits after 5 min idle; the next click cold-starts it again (~150 ms).
# stdlib python + the openssl binary only. Enable per host with
# `custom.cnl2.enable = true;` in hosts/<name>/default.nix.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.custom.cnl2;

  cnl2 = pkgs.writers.writePython3Bin "cnl2-decrypt" {
    doCheck = false;
  } (builtins.readFile ./cnl2.py);
in
{
  options.custom.cnl2 = {
    enable = lib.mkEnableOption "local Click'n'Load 2 decryptor";

    port = lib.mkOption {
      type = lib.types.port;
      default = 9666;
      description = ''
        Local port to listen on. Most CNL buttons hardcode 9666; change
        this only for testing or to resolve a port conflict.
      '';
    };

    clipboard = lib.mkOption {
      type = lib.types.enum [
        "auto"
        "wayland"
        "x11"
        "none"
      ];
      default = "auto";
      description = "Clipboard backend. auto tries wl-copy, then xclip.";
    };

    notify = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Show a desktop notification after capturing links.";
    };

    logLevel = lib.mkOption {
      type = lib.types.enum [
        "debug"
        "info"
        "warning"
      ];
      default = "info";
      description = ''
        Journal verbosity. info logs one line per capture (plus warnings);
        debug adds every request line, preflight, per-URL and password
        lines — use it when a hoster misbehaves. Password lines stay
        &lt;hidden&gt; unless CNL2_LOG_PASSWORD=1 is set in the
        environment (opt-in, deliberately not an option).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # The one-shot CLI (`cnl2-decrypt --html < form.html`) on PATH, plus
    # openssl for it: the CLI's decrypt backend falls back to a $PATH
    # lookup and openssl is in no systemPackages (probed 2026-12-06) — the
    # service itself gets the store path via CNL2_OPENSSL below. Same
    # derivation the unit already references: no closure growth.
    home.packages = [
      cnl2
      pkgs.openssl
    ];

    systemd.user.sockets.cnl2 = {
      Unit = {
        Description = "Click'n'Load 2 listener (127.0.0.1:${toString cfg.port})";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
      };
      Socket = {
        ListenStream = [
          "127.0.0.1:${toString cfg.port}"
          "[::1]:${toString cfg.port}"
        ];
        # Lets the ::1 bind succeed when the address isn't assigned yet
        # (session-start race). It does NOT make a failing v6 listener
        # non-fatal: on a host without IPv6 the whole socket unit still
        # fails (Brave review 2026-12-09; fine — yoga has IPv6).
        FreeBind = true;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };

    # Triggered by cnl2.socket (implicit Requires+/After= there); no
    # Install section — it must never auto-start outside activation.
    systemd.user.services.cnl2 = {
      Unit = {
        Description = "Click'n'Load 2 decryptor (127.0.0.1:${toString cfg.port})";
        PartOf = [ "graphical-session.target" ];
        StartLimitIntervalSec = 30;
        StartLimitBurst = 5;
      };

      Service = {
        ExecStart = "${cnl2}/bin/cnl2-decrypt";
        Restart = "on-failure";
        RestartSec = "2s";

        # systemd creates $XDG_RUNTIME_DIR/cnl2 and exports
        # $RUNTIME_DIRECTORY; the script writes last.txt/last.json there.
        # Preserve: the idle exit must not wipe /last.
        RuntimeDirectory = "cnl2";
        RuntimeDirectoryPreserve = true;

        # wl-copy/xclip fork and keep serving the clipboard after the
        # service exits (idle timeout); killing the whole cgroup would
        # clear the clipboard (same trick as noctalia.service).
        KillMode = "process";

        Environment = [
          "CNL2_PORT=${toString cfg.port}"
          "CNL2_CLIPBOARD=${cfg.clipboard}"
          "CNL2_NOTIFY=${if cfg.notify then "1" else "0"}"
          "CNL2_LOG_LEVEL=${cfg.logLevel}"
          "CNL2_WL_COPY=${pkgs.wl-clipboard}/bin/wl-copy"
          "CNL2_XCLIP=${pkgs.xclip}/bin/xclip"
          "CNL2_NOTIFY_SEND=${pkgs.libnotify}/bin/notify-send"
          "CNL2_OPENSSL=${pkgs.openssl}/bin/openssl"
        ];

        # Explicit so `journalctl --user -t cnl2-decrypt` (app lines only,
        # no systemd noise) is stable regardless of how systemd derives
        # the default identifier. An Environment=SYSLOG_IDENTIFIER would
        # do nothing here — journald labels the unit's stdout streams via
        # this directive, not process environment.
        SyslogIdentifier = "cnl2-decrypt";

        NoNewPrivileges = true;
        # "full" keeps /run/user and /tmp writable; "strict" can break
        # clipboard helpers and the runtime state directory.
        ProtectSystem = "full";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
          "AF_NETLINK"
        ];

        # Hardening round 2026-12-19: `systemd-analyze --user security`
        # scored 8.5 EXPOSED with just the block above. These are pure
        # negative declarations — the script only talks on its inherited
        # sockets, stdout and the clipboard helpers, so none of them
        # should bite. AF_NETLINK stays until a live click proves
        # wl-copy never needed it. Re-check with
        # `systemd-analyze --user security cnl2.service` after the switch.
        LockPersonality = true;
        RestrictNamespaces = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelControlGroups = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictSUIDSGID = true;
        RestrictRealtime = true;
        SystemCallFilter = [ "@system-service" ];
        UMask = "0077";
      };
    };
  };
}
