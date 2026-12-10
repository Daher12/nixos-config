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
    enableOpenCL = lib.mkEnableOption "OpenCL (Compute Runtime — intel-compute-runtime covers Tiger Lake and newer; Gen8–Gen11 needs intel-compute-runtime-legacy1)";
    enableVpl = lib.mkEnableOption "VPL (Video Processing Library — vpl-gpu-rt supports Tiger Lake and newer)";
    enableGuc = lib.mkEnableOption "GuC/HuC firmware loading (i915-only kernel param; inert under the xe driver)";
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # Base Graphics Stack (Enables global OpenGL/Mesa)
        hardware.graphics = {
          enable = true;
          extraPackages =
            with pkgs;
            # libvdpau-va-gl dropped 2026-12-10 (review round): nothing in
            # the fleet consumes VDPAU — same rationale as amd-gpu.nix,
            # where Mesa ≥25.3 removed radeonsi VDPAU outright. VA-API apps
            # talk to intel-media-driver directly.
            [
              intel-media-driver
            ]
            ++ lib.optional cfg.enableOpenCL pkgs.intel-compute-runtime
            ++ lib.optional cfg.enableVpl pkgs.vpl-gpu-rt;
        };

        # Intel hosts run thermald (previously set per-host on latitude and
        # nix-media); mkDefault so a host can still opt out.
        services.thermald.enable = lib.mkDefault true;
      }

      # Firmware: GuC submission + HuC load. Kernel ≥7.x param semantics:
      # 1=GuC submission, 2=HuC load, so 3 = submission + HuC. Kept explicit
      # instead of the -1 auto default so a kernel bump can't silently move
      # firmware behavior on the transcode host; ADL firmware is signed, so
      # no taint. (Review round 2026-12-10: the value stays — the reviewer's
      # "inert under xe" doesn't apply, ADL-N binds i915.)
      (lib.mkIf cfg.enableGuc {
        hardware.enableRedistributableFirmware = true;
        boot.kernelParams = [ "i915.enable_guc=3" ];
      })
    ]
  );
}
