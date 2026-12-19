{
  config,
  lib,
  ...
}:

let
  cfg = config.hardware.amd-gpu;
in
{
  options.hardware.amd-gpu = {
    enable = lib.mkEnableOption "AMD GPU support";
  };

  config = lib.mkIf cfg.enable {

    # No initrd load here: udev autoloads amdgpu in stage 2. The laptops
    # boot Plymouth on simpledrm, and amdgpu in the initrd evicts it (LUKS
    # prompt delay or text-mode fallback). A host that wants early KMS sets
    # hardware.amdgpu.initrd.enable itself.

    # Mesa provides VA-API natively for AMD (radeonsi) — no extraPackages
    # needed, and libva picks the driver from the DRM node, so no
    # LIBVA_DRIVER_NAME either. VDPAU is gone entirely: Mesa 25.3.0 removed
    # the VDPAU frontend (no libvdpau_radeonsi anymore).
    # Other packages deliberately absent — none has a consumer in the fleet:
    #   rocmPackages.clr — no OpenCL user anywhere
    #   libva-vdpau-driver — VA-API-on-VDPAU bridge for NVIDIA; radeonsi has
    #     native VA-API
    #   libvdpau-va-gl + VDPAU_DRIVER=va_gl — routed VDPAU consumers
    #     through a slow VA-API/OpenGL wrapper (moot: radeonsi ships no VDPAU
    #     at all)
    #   enable32Bit — no 32-bit (Steam/Wine) workload on any AMD host
    hardware.graphics.enable = true;
  };
}
