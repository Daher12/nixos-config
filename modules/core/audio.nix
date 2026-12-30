{ config, lib, ... }:

let
  desktop = config.features.desktop-gnome.enable || config.features.desktop-niri.enable;
in
{
  # rtkit is only meaningful for the pipewire/wireplumber clients; tying the
  # default to pipewire.enable keeps headless hosts (nix-media) from pulling
  # the rtkit setuid wrapper for nothing (audit 2026-11-26).
  security.rtkit.enable = lib.mkDefault config.services.pipewire.enable;

  services.pipewire = {
    enable = lib.mkDefault desktop;
    alsa.enable = lib.mkDefault true;
    alsa.support32Bit = lib.mkDefault true;
    pulse.enable = lib.mkDefault true;
    # jack.enable dropped for 26.11: upstream deprecated it (it injects a
    # global LD_LIBRARY_PATH). No JACK client exists in the fleet; a future
    # one uses the `pw-jack` wrapper instead.
    # Only the ceiling is pinned: rate 48000 / quantum 1024 are the
    # PipeWire defaults so clients can keep their low-latency defaults;
    # the cap stops a client from ballooning the graph to the 8192 default
    # (~171 ms at 48 kHz).
    extraConfig.pipewire."10-clock-max-quantum" = {
      "context.properties" = {
        "default.clock.max-quantum" = 2048;
      };
    };
  };
}
