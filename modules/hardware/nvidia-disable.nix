{ config, lib, ... }:

let
  cfg = config.hardware.nvidia-disable;
in
{
  options.hardware.nvidia-disable = {
    enable = lib.mkEnableOption "completely disable Nvidia GPU";
  };

  config = lib.mkIf cfg.enable {
    boot = {
      # Stage-2 blacklist (lands in generated /etc/modprobe.d/nixos.conf).
      # This host's initrd ships no nouveau (hardware-configuration.nix), so
      # no initrd-side knob is needed. nova_core/nova_drm are the newer
      # in-tree NVIDIA drivers (Turing+ PCI IDs only — inert on this
      # pre-Turing dGPU, blacklisted for future-proofing).
      blacklistedKernelModules = [
        "nouveau"
        "nvidia"
        "nvidia_drm"
        "nvidia_modeset"
        "nova_core"
        "nova_drm"
      ];

      # No-op while nouveau is blacklisted; protects against an accidental
      # manual load.
      kernelParams = [ "nouveau.modeset=0" ];
    };

    services.udev.extraRules = ''
      # Remove NVIDIA USB xHCI Host Controller devices, if present
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x0c0330", ATTR{power/control}="auto", ATTR{remove}="1"
      # Remove NVIDIA USB Type-C UCSI devices, if present
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x0c8000", ATTR{power/control}="auto", ATTR{remove}="1"
      # Remove NVIDIA Audio devices, if present
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x040300", ATTR{power/control}="auto", ATTR{remove}="1"
      # Remove NVIDIA VGA/3D controller devices
      ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x03[0-9]*", ATTR{power/control}="auto", ATTR{remove}="1"
    '';
  };
}
