{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.core.sysctl;
in
{
  options.core.sysctl = {
    optimizeForServer = lib.mkEnableOption "server-oriented sysctl defaults";
  };

  config =
    let
      # mkDefault throughout, matching desktopSysctl (2026-12-10 review).
      serverSysctl = {
        "vm.swappiness" = lib.mkDefault 10;
        "vm.vfs_cache_pressure" = lib.mkDefault 50;
        "vm.dirty_background_bytes" = lib.mkDefault 134217728;
        "vm.dirty_bytes" = lib.mkDefault 536870912;
        # max_user_instances removed 2026-12-10: NixOS defaults it to 524288
        # (config/sysctl.nix) — the old 1024 was a regression against that
        # floor. somaxconn likewise dropped: the kernel defaults to 4096
        # since 5.4. max_user_watches stays PLAIN on purpose: upstream pins
        # its own 524288 with mkDefault, and an mkDefault here (same
        # priority) would be a conflicting-definition eval error.
        "fs.inotify.max_user_watches" = 1048576;
        "net.ipv4.ip_local_port_range" = lib.mkDefault "10240 65535";
        # file-max floor for the many-open-files server workload, moved here
        # 2026-12-10: nothing in NixOS or systemd sets fs.file-max — the
        # kernel auto-default scales with RAM and beats 2M on 32GB yoga, so
        # pinning it fleet-wide was a silent downgrade there.
        "fs.file-max" = lib.mkDefault 2097152;
      };
      desktopSysctl = {
        "vm.dirty_ratio" = lib.mkDefault 10;
        "vm.dirty_background_ratio" = lib.mkDefault 5;
        "vm.dirty_writeback_centisecs" = lib.mkDefault 1500;
        # dirty_expire_centisecs dropped: 3000 is the kernel default.
      };
    in
    {
      boot.kernel.sysctl = {
        # systemd.coredump is force-disabled (core/systemd.nix), which leaves
        # kernel.core_pattern at the default "core" — crashing processes then
        # dump multi-GB files into their cwd. Piping into a true-exiting
        # handler consumes the core instead. NOTE: the path must actually
        # exist — NixOS ships no /bin/false (only /bin/sh), and a missing
        # helper makes the kernel log a coredump-failure line per crash —
        # hence the absolute store path.
        "kernel.core_pattern" = "|${pkgs.coreutils}/bin/false";
      }
      // (if cfg.optimizeForServer then serverSysctl else desktopSysctl);
    };
}
