{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.hardware.intel-gpu;
in
{
  options.hardware.intel-gpu = {
    enable = lib.mkEnableOption "Intel GPU support";

    # intel-compute-runtime covers Tiger Lake and newer; Gen8–Gen11 needs
    # intel-compute-runtime-legacy1.
    enableOpenCL = lib.mkEnableOption "OpenCL (Intel Compute Runtime)";

    # vpl-gpu-rt supports Tiger Lake and newer.
    enableVpl = lib.mkEnableOption "VPL (Intel Video Processing Library)";

    # i915-only kernel param; inert under the xe driver.
    enableGuc = lib.mkEnableOption "GuC/HuC firmware loading";
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # Base Graphics Stack (Enables global OpenGL/Mesa)
        hardware.graphics = {
          enable = true;
          # No VDPAU bridge: nothing in the fleet consumes VDPAU, and VA-API
          # apps talk to intel-media-driver directly (same rationale as
          # amd-gpu.nix).
          extraPackages = [
            pkgs.intel-media-driver
          ]
          ++ lib.optional cfg.enableOpenCL pkgs.intel-compute-runtime
          ++ lib.optional cfg.enableVpl pkgs.vpl-gpu-rt;
        };

        # Intel hosts run thermald; mkDefault so a host can still opt out.
        services.thermald.enable = lib.mkDefault true;
      }

      # Firmware: GuC submission + HuC load. i915 takes a bitmask: 1 = GuC
      # submission, 2 = HuC load, so 3 = both. Kept explicit instead of the
      # -1 auto default so a kernel bump can't silently move firmware
      # behavior on the transcode host. nix-media is an ADL-N part that
      # binds i915, not xe, so the param takes effect; ADL firmware is
      # signed, so no taint.
      (lib.mkIf cfg.enableGuc {
        hardware.enableRedistributableFirmware = true;
        boot.kernelParams = [ "i915.enable_guc=3" ];
      })
    ]
  );
}
