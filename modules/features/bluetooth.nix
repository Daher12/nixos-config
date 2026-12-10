{
  config,
  lib,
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
