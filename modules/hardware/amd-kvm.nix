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
      # initrd inclusion just bloats every initrd. Listing kvm-amd alone is
      # enough — it depends on kvm (and ccp), which modprobe loads first.
      # List options merge across modules — no ordering needed.
      kernelModules = [ "kvm-amd" ];

      # kvm_amd.avic defaults to "auto", which turns AVIC on only for Zen 4+
      # parts with x2AVIC. This SoC (Zen 3+) has plain AVIC only, so auto
      # leaves it off and the explicit avic=1 is what enables it.
      extraModprobeConfig = ''
        options kvm_amd avic=1
      '';
    };
  };
}
