# ZSWAP swap cache (yoga, 2026-12-14 — replaces features.zram on this host).
#
# zswap is a compressed write-back cache in front of the (only) disk
# swapfile — not a second swap device. That is the whole reason yoga moved
# off zram: hibernation needs no device dance (nothing to swapoff /
# re-create / heal around the image; the s2h hook just flips
# /sys/module/zswap/parameters/enabled), so the October 2026 zram failure
# class (EBUSY on comp_algorithm, ENOENT after reset, the s2h resume race)
# is structurally gone. Decision record: REPO_OVERVIEW § Power tuning
# status (yoga).
#
# Kernel facts verified live on 7.3.8-zen1:
#   * no zpool parameter exists any more (zbud/z3fold removed upstream;
#     zsmalloc is the only allocator, and it is built into the zen kernel
#     together with the zstd crypto module — no initrd/module concerns);
#   * shrinker_enabled defaults to N and stays there ON PURPOSE: the NVMe
#     must keep sleeping on battery, so proactive cold-page writeback to
#     the file is not wanted — the pool is bounded by max_pool_percent
#     instead;
#   * a runtime-disabled zswap stops storing new pages but leaves the pool
#     resident until pages fault back — the s2h hook relies on exactly
#     this (pre:hibernate disables, post:hibernate re-enables).
#
# The sysctls below moved here from modules/features/zram.nix so they do
# not silently vanish with features.zram.enable = false. They are zram-era
# tuning that carries over unchanged: with compressed swap in RAM and a
# fast NVMe behind it, prefer swapping over page-cache thrash
# (swappiness=100), no swap readahead (page-cluster=0), no watermark
# boost, wake kswapd early (watermark_scale_factor=125 — yoga's measured
# memory-stall load was ~0.3 % of CPU time, so the expected effect is
# small and it costs a little page cache).

{
  config,
  lib,
  ...
}:

let
  cfg = config.features.zswap;
in
{
  options.features.zswap = {
    enable = lib.mkEnableOption "zswap compressed swap cache in front of the disk swapfile";

    compressor = lib.mkOption {
      type = lib.types.enum [
        "lz4"
        "lz4hc"
        "lzo"
        "lzo-rle"
        "zstd"
        "deflate"
        "842"
      ];
      default = "zstd";
      description = ''
        zswap compression algorithm. zstd = the zen kernel's built-in
        default and a better ratio at acceptable cost (swap volume is
        small here and the shrinker stays off, so the NVMe sleeps either
        way); lz4 = lower CPU per page if an A/B ever shows zstd stalls.
      '';
    };

    maxPoolPercent = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 20;
      description = ''
        Maximum size of the zswap pool as a percentage of RAM — a TRUE
        physical cap (incompressible pages bypass straight to the disk
        swapfile instead of hard-failing, unlike zram's mem_limit). 20%
        of yoga's 14.8G ≈ 3.0G. Each stored page also reserves a slot in
        the backing swapfile, so a big pool narrows the hibernation
        envelope; lower this before growing the swapfile if heavy
        sessions get tight (REPO_OVERVIEW § hibernation envelope).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    boot.kernelParams = [
      "zswap.enabled=1"
      "zswap.compressor=${cfg.compressor}"
      "zswap.max_pool_percent=${toString cfg.maxPoolPercent}"
      # No zswap.zpool: the parameter is gone (zsmalloc only). No
      # shrinker_enabled: the kernel default N is wanted (NVMe sleep).
    ];

    boot.kernel.sysctl = {
      "vm.swappiness" = lib.mkDefault 100;
      "vm.watermark_boost_factor" = lib.mkDefault 0;
      "vm.page-cluster" = lib.mkDefault 0;
      "vm.watermark_scale_factor" = lib.mkDefault 125;
    };

    # zswap intercepts swap-out in front of EVERY swap device, zram
    # included — the two together double-compress the same pages.
    # profiles/laptop.nix defaults zram on (latitude still uses it), so a
    # host switching to zswap must flip zram off explicitly. attrByPath
    # keeps single-module imports (tests importing only this module)
    # evaluating.
    assertions = [
      {
        assertion =
          !(lib.attrByPath [
            "features"
            "zram"
            "enable"
          ] false config);
        message = "features.zswap conflicts with features.zram.enable — zswap fronts every swap device, zram included (double compression). Disable one.";
      }
    ];
  };
}
