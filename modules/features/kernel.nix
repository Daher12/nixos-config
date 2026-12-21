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
      # kernel.sched_autogroup_enabled not pinned (dropped 2026-12-19): the
      # old pin to 0 only preserved what the removed system76-scheduler
      # enforced. The kernel default (1) gives each tty session its own
      # scheduler group, so terminal workloads don't starve the desktop.
    };
  };
}
