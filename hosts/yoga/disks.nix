_: # No arguments used in this module
let
  # noatime implies nodiratime; space_cache=v2 and the ssd allocator hint
  # are kernel defaults (the extra flags were dropped 2026-10-24). compress
  # (not compress-force) skips incompressible data — VM images and media are
  # already compressed and would only burn CPU (switched 2026-12-17).
  btrfsOpts = [
    "compress=zstd:1"
    "noatime"
    "discard=async"
  ];
in
{
  disko.devices = {
    disk.main = {
      type = "disk";
      device = "/dev/nvme0n1";
      content = {
        type = "gpt";
        partitions = {
          ESP = {
            label = "ESP";
            name = "ESP";
            size = "2G";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [
                "fmask=0077"
                "dmask=0077"
                # Automount: /boot was the last local mount every boot and
                # gated local-fs.target -> sysinit.target -> the session. On
                # 2026-12-18 the mount landed at 4.8 s into userspace, 2.9 s
                # after its ESP fsck finished (1.8 s); an fsck->bluetoothd
                # proxy showed the stall in 5 of 6 boots (2.3-4.0 s beyond the
                # 0.3 s a fast boot takes). Cause not identified. Nothing at
                # boot needs the ESP mounted; Lanzaboote and logind trigger it
                # on first access.
                "x-systemd.automount"
              ];
            };
          };
          crypt = {
            name = "cryptroot";
            label = "cryptroot";
            size = "100%";
            content = {
              type = "luks";
              name = "cryptroot";
              settings.allowDiscards = true;
              content = {
                type = "btrfs";
                extraArgs = [ "-f" ];
                subvolumes = {
                  "@" = {
                    mountpoint = "/";
                    mountOptions = btrfsOpts;
                  };
                  "@nix" = {
                    mountpoint = "/nix";
                    mountOptions = btrfsOpts;
                  };
                  "@persist" = {
                    mountpoint = "/persist";
                    mountOptions = btrfsOpts;
                  };
                };
              };
            };
          };
        };
      };
    };
  };
}
