{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.features.bluetooth;
in
{
  options.features.bluetooth = {
    enable = lib.mkEnableOption "Bluetooth support";
  };

  config = lib.mkIf cfg.enable {
    hardware.bluetooth = {
      enable = true;
      # powerOnBoot not set: true is the upstream default.
      settings = {
        General = {
          Experimental = true;
          # FastConnectable dropped 2026-12-10 (review round): BlueZ's
          # main.conf documents the trade-off as "increased power
          # consumptions" — not worth it on battery-powered laptops.
        };
      };
    };

    # Hibernate resumes re-block the radio: 2026-12-10..18 bluetoothd logged
    # "Failed to set mode: Blocked through rfkill (0x12)" 1-2 s after
    # "hibernation exit" on 9 of 11 hibernate resumes, and never after an
    # s2idle resume. At boot that block is the wanted state — the radio stays off
    # until switched on from the desktop (Noctalia's toggle unblocks and powers
    # it; a Naga Pro connected 2 s after a toggle on 2026-12-16) — so nothing
    # unblocks at boot. Only carry a session's "on" across a hibernate:
    # remember Powered before sleeping, re-apply after the wake.
    # bluetoothctl BLOCKS FOREVER when org.bluez is not on D-Bus (the
    # 2026-11-28 bt-unblock hung host-units-smoke at its 900 s boot timeout)
    # — every call is time-boxed.
    powerManagement.powerDownCommands = ''
      if ${pkgs.coreutils}/bin/timeout 5 ${pkgs.bluez}/bin/bluetoothctl show 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q 'Powered: yes'; then
        ${pkgs.coreutils}/bin/touch /run/bluetooth-was-on
      else
        ${pkgs.coreutils}/bin/rm -f /run/bluetooth-was-on
      fi
    '';

    systemd.services.bluetooth-resume-power = {
      description = "Re-power Bluetooth after resume when it was on before sleep";
      after = [
        "hibernate.target"
        "bluetooth.service"
      ];
      wantedBy = [ "hibernate.target" ];
      unitConfig = {
        ConditionPathExists = "/run/bluetooth-was-on";
        ConditionPathExistsGlob = "/sys/class/bluetooth/hci*";
      };
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "30s";
      };
      path = [
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.util-linux
        pkgs.bluez
      ];
      script = ''
        rfkill unblock bluetooth || true
        i=0
        while [ "$i" -lt 5 ] && ! timeout 5 bluetoothctl show 2>/dev/null | grep -q '^Controller'; do
          sleep 1
          i=$((i + 1))
        done
        timeout 10 bluetoothctl power on || true
      '';
    };

    # No pairing agent here anymore. bt-agent (-c NoInputNoOutput, JustWorks
    # auto-accept) existed only because the retired lucid/quickshell stack
    # exposed no BlueZ agent — its 2026-10-06 journal showed bluetoothd "No
    # agent available for request type 2" on every new pairing. Obsolete
    # since the noctalia 5.6.0 bump (2026-12-03): noctalia registers its own
    # Agent1 with capability KeyboardDisplay and requests default
    # (src/dbus/bluetooth/bluetooth_agent.cpp), and GNOME ships an agent on
    # the gnome hosts. Both are session-scoped: pairing happens from the
    # desktop, and pre-login/headless pairing is no longer auto-accepted
    # (the JustWorks MITM trade-off goes away with it).
  };
}
