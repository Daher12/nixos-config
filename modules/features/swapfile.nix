# Disk swap, shared by both laptops.
#
# Why disk swap at all: the fleet learned on yoga that compressed-RAM-only
# swap + oomd's ManagedOOMSwap=kill ends in killed sessions, not slowness.
# Priority is left unset -> the kernel assigns a negative one. On zram
# hosts (latitude) the file sorts BELOW zram (priority 10) as overflow.
# On yoga (zswap since 2026-12-14) it is the ONLY swap device and zswap's
# backing store — every pool page also reserves a slot in it. NixOS
# creates the file via mkswapfile (NOCOW-safe on btrfs); hosts own the
# size and any location rationale (hibernation offset bookkeeping lives
# in hosts/yoga, not here).

{
  config,
  lib,
  ...
}:

let
  cfg = config.features.swapfile;
in
{
  options.features.swapfile = {
    enable = lib.mkEnableOption "disk swapfile (overflow tier below zram; the only swap device and zswap's backing store on yoga)";

    sizeMiB = lib.mkOption {
      type = lib.types.int;
      default = 8 * 1024;
      description = "Swapfile size in MiB";
    };

    device = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/swap/swapfile";
      description = "Swapfile path; its parent directory must be persisted under impermanence";
    };
  };

  config = lib.mkIf cfg.enable {
    swapDevices = [
      {
        inherit (cfg) device;
        size = cfg.sizeMiB;
      }
    ];
  };
}
