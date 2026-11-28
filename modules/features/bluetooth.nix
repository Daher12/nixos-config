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
          FastConnectable = true;
        };
      };
    };

    # BlueZ refuses every NEW pairing unless an agent answers the SSP
    # confirmation/passkey request. 2026-10-06 journal (retired lucid/
    # quickshell stack): 13 failed pair attempts via the then-lucid BT
    # panel — bluetoothd "No agent available for request type 2" and
    # quickshell "Failed to pair: Authentication Failed" line up to the
    # second. quickshell exposes no
    # AgentManager/RegisterAgent API and nothing else registers an
    # agent; already-paired devices keep working off cached link keys.
    # bt-agent with NoInputNoOutput makes BlueZ use JustWorks
    # (auto-accept, no passkey UI) — no MITM protection during pairing,
    # accepted for a personal laptop.
    systemd.services.bt-agent = {
      description = "Headless BlueZ pairing agent";
      after = [ "bluetooth.service" ];
      partOf = [ "bluetooth.service" ];
      # bluetooth.target does not exist on this host (verified 2026-10-06)
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.bluez-tools}/bin/bt-agent -c NoInputNoOutput";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    # EC rfkill wedge, bluetooth side (journal 2026-11-28): this hardware
    # soft-blocks both bluetooth rfkills (ideapad_bluetooth + hci0) at every
    # boot and resume, leaving the controller Powered:no/off-blocked, so
    # bluetoothd fails its init (BAP/ISO lines, "Failed to set mode: Failed
    # (0x03)", both bonded BLE devices fail to re-add). iwd self-heals the
    # identical wifi-side wedge; nothing did this for BT. Unblock at boot
    # and after every suspend/hibernate resume (same sleep-target idiom as
    # yoga-wifi-resume-heal), then make the power state deterministic.
    #
    # The sysfs gate + hard timeout are load-bearing: bluetoothctl BLOCKS
    # FOREVER when org.bluez is not on D-Bus (BT-less hardware: bluetoothd
    # skips itself via ConditionPathIsDirectory=/sys/class/bluetooth, and a
    # wantedBy=multi-user oneshot that never exits holds the whole target —
    # host-units-smoke hit the 900 s boot timeout exactly this way on
    # 2026-11-28). `|| true` guards exit codes, not hangs. The poll also
    # covers the real-machine case: after the rfkill unblock the USB device
    # must re-enumerate before hci0 exists to power on.
    systemd.services.bt-unblock = {
      description = "Unblock Bluetooth radio (EC rfkill wedge)";
      wantedBy = [
        "multi-user.target"
        "suspend.target"
        "hibernate.target"
      ];
      after = [
        "bluetooth.service"
        "suspend.target"
        "hibernate.target"
      ];
      serviceConfig.Type = "oneshot";
      path = [
        pkgs.coreutils
        pkgs.util-linux
        pkgs.bluez
      ];
      script = ''
        rfkill unblock bluetooth || true
        i=0
        while [ "$i" -lt 10 ] && ! ls /sys/class/bluetooth/ 2>/dev/null | grep -q '^hci'; do
          sleep 1
          i=$((i + 1))
        done
        if ls /sys/class/bluetooth/ 2>/dev/null | grep -q '^hci'; then
          timeout 10 bluetoothctl power on || true
        else
          echo "no HCI adapter after rfkill unblock (BT-less hardware?) - done"
        fi
      '';
    };
  };
}
