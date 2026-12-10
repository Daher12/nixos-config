{
  config,
  lib,
  ...
}:

let
  cfg = config.hardware.amd-kvm;
in
{
  options.hardware.amd-kvm.enable = lib.mkEnableOption "AMD KVM (kvm-amd)";

  config = lib.mkIf cfg.enable {
    boot = {
      # Stage-2 load only: nothing virtualizes inside the initrd, and
      # initrd inclusion just bloats every initrd (kvm/kvm-amd lived in
      # initrd.kernelModules until 2026-10-24). List options merge across
      # modules — no ordering needed.
      kernelModules = [
        "kvm"
        "kvm-amd"
      ];

      # npt=1 dropped 2026-12-10 (review round): upstream default already on.
      # avic is off by default; verified effective on this SoC
      # (dmesg: "kvm_amd: AVIC enabled").
      extraModprobeConfig = ''
        options kvm_amd avic=1
      '';
    };
  };
}
