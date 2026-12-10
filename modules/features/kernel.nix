{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.features.kernel;
  # hardened/lqx/xanmod dropped 2026-12-10: hardened and lqx throw in
  # nixpkgs 26.05 ("removed due to lack of maintenance") and xanmod is
  # unused — keeping them in the enum only invited a broken switch.
  kernelPackages = {
    default = pkgs.linuxPackages;
    latest = pkgs.linuxPackages_latest;
    zen = pkgs.linuxPackages_zen;
  };
in
{
  options.features.kernel = {
    enable = lib.mkEnableOption "custom kernel variant and parameters";

    variant = lib.mkOption {
      type = lib.types.enum [
        "default"
        "latest"
        "zen"
      ];
      default = "default";
      description = "Kernel variant";
    };

    extraParams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "quiet"
        "splash"
      ];
      description = "Additional kernel command line parameters";
    };
  };

  config = lib.mkIf cfg.enable {
    boot = {
      kernelPackages = lib.mkDefault kernelPackages.${cfg.variant};
      # mkAfter: on the kernel command line the LAST occurrence of a module
      # parameter wins, so explicit host params must land behind anything
      # another module generates in order to win a duplicate.
      kernelParams = lib.mkAfter cfg.extraParams;

      kernel.sysctl = lib.mkIf (cfg.variant == "zen") {
        # 0 = the long-running EFFECTIVE value: system76-scheduler forced
        # autogroup off fleet-wide until its removal (2026-11-25 perf round).
        # Pinning 0 keeps behavior identical after that removal; the kernel
        # default would be 1.
        "kernel.sched_autogroup_enabled" = 0;
      };
    };
  };
}
