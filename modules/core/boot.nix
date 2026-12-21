{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.core.boot;
  sbActive = config.features.secureboot.enable;
in
{
  options.core.boot = {
    silent = lib.mkEnableOption "silent boot with Plymouth";
    # Defaults are the fleet values (bgrt + 2G RAM /tmp on every host);
    # servers override size (nix-media: 4G) in their host module.
    plymouth.theme = lib.mkOption {
      type = lib.types.enum [
        "bgrt"
        "spinner"
        "script"
        "text"
      ];
      default = "bgrt";
      description = "Plymouth theme to use";
    };
    tmpfs = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Mount /tmp in RAM";
      };
      size = lib.mkOption {
        type = lib.types.str;
        default = "2G";
        description = "Size of tmpfs";
      };
    };
  };

  config = {
    boot = {
      # 3, not 0: plymouth hides the console on silent hosts anyway, and
      # WARN-level lines stay usable if the splash ever fails. This pin's
      # kernel.nix emits only `loglevel=N` for it (no `quiet` — silent hosts
      # get that from kernelParams below, and the plymouth module adds
      # `splash` itself). Was `if silent then 0 else 3` plus a second
      # `loglevel=3` param — the cmdline carried both, last one won.
      consoleLogLevel = lib.mkDefault 3;
      initrd = {
        systemd = {
          # 26.11: boot.initrd.systemd.enable was removed — systemd stage 1
          # is the only stage 1 now, so there is nothing to enable.
          services."systemd-cryptsetup@".after = lib.mkIf cfg.silent [ "plymouth-start.service" ];
          # For the two-step themes (bgrt/spinner), exclude
          # label-freetype.so / label-pango.so from the initrd. These were
          # added upstream (Fedora 42 / NixOS 26.05) to render a device-name
          # label below the LUKS prompt; two-step.so draws the password
          # widget itself. script/text themes get their text rendering FROM
          # the label plugins, so they keep them. (Upstream 26.05 copies the
          # same full plugin set from the themesEnv buildEnv — this override
          # is upstream-list minus label-*, not a smaller copy list.)
          contents = lib.mkIf cfg.silent {
            "/etc/plymouth/plugins".source = lib.mkForce (
              let
                labelFree = builtins.elem cfg.plymouth.theme [
                  "bgrt"
                  "spinner"
                ];
                # Splash module the theme loads (bgrt and spinner are both
                # two-step themes) — checked by the guard below.
                module = if labelFree then "two-step" else cfg.plymouth.theme;
                pluginSource = pkgs.buildEnv {
                  name = "plymouth-all-plugins";
                  paths = [ config.boot.plymouth.package ] ++ config.boot.plymouth.themePackages;
                };
              in
              pkgs.runCommand "plymouth-initrd-plugins" { } ''
                mkdir -p $out/renderers
                for f in ${pluginSource}/lib/plymouth/*.so; do
                  [ -e "$f" ] || continue
                  name=$(basename "$f")
                  case "$name" in
                    label-*) ${if labelFree then "" else ''cp "$f" "$out/"''} ;;
                    *) cp "$f" "$out/" ;;
                  esac
                done
                for f in ${pluginSource}/lib/plymouth/renderers/*.so; do
                  [ -e "$f" ] || continue
                  name=$(basename "$f")
                  case "$name" in
                    x11.so) ;;
                    *) cp "$f" "$out/renderers/" ;;
                  esac
                done
                # Build-time guard: this override re-implements upstream's
                # copy list (nixos/modules/system/boot/plymouth.nix). A
                # nixpkgs bump that moves the plugin dir empties the globs
                # above — fail the build instead of shipping a splash-less
                # initrd. Upstream drift that ADDS files is not caught here.
                # script/text themes keep the label-*.so files — guard the
                # freetype one too.
                { test -e "$out/${module}.so" && test -e "$out/details.so" && test -e "$out/renderers/drm.so"${
                  lib.optionalString (!labelFree) ''&& test -e "$out/label-freetype.so"''
                }; } || {
                  echo "ERROR: plymouth initrd plugins incomplete — upstream layout changed?" >&2
                  exit 1
                }
              ''
            );
          };
        };
        # compressor zstd is not set: it is the 26.05 default (stage-1.nix);
        # the args below are the non-default part.
        compressorArgs = [
          "-3"
          "-T0"
        ];
      };

      plymouth = lib.mkIf cfg.silent {
        enable = true;
        inherit (cfg.plymouth) theme;
      };
      # `splash`/`loglevel` deliberately NOT listed: the plymouth module and
      # consoleLogLevel emit both (duplicates here let the last `loglevel=3`
      # silently override consoleLogLevel's value). nowatchdog moved to
      # profiles/laptop.nix — it is a power setting, not a boot-quietness
      # one, and the old coupling left it ON on non-silent nix-media.
      # systemd.show_status likewise NOT listed: `quiet` already makes systemd
      # default it to `error` — failed-unit lines stay visible when the splash
      # is absent, boot is otherwise quiet. The old explicit `false` hid the
      # failure lines too (systemd(1), KERNEL COMMAND LINE).
      kernelParams = lib.mkIf cfg.silent [
        "quiet"
        "plymouth.use-simpledrm"
        "vt.global_cursor_default=0"
        "udev.log_level=3"
        "systemd.log_level=warning"
      ];
      loader = {
        timeout = lib.mkDefault 3;
        systemd-boot = {
          enable = lib.mkDefault (!sbActive);
          # No boot-time editor (upstream default is on): it lets anyone at
          # the console append arbitrary kernel params. Generations stay
          # selectable. On the Secure Boot laptops lanzaboote owns the loader,
          # so nixpkgs' boot.loader.systemd-boot.bootCounting is inert there;
          # its own automatic-rollback knob (boot.lanzaboote.bootCounting)
          # stays off too — manual generation selection is the rollback path.
          editor = lib.mkDefault false;
          # Trims boot ENTRIES + ESP kernels only — it never removes
          # profile generations; store growth is bounded by the nix.gc
          # window instead (see modules/core/nix.nix).
          configurationLimit = lib.mkDefault 10;
          # consoleMode "keep" is not set: it is the upstream default.
        };
        efi.canTouchEfiVariables = lib.mkDefault true;
        # efiSysMountPoint /boot is not set: it is the upstream default.
      };
      tmp = lib.mkIf cfg.tmpfs.enable {
        useTmpfs = true;
        tmpfsSize = cfg.tmpfs.size;
      };
    };

    # No scheduler udev rule: the kernel already defaults to `none` on
    # NVMe and `mq-deadline` on SATA SSDs — the old rotational=="0" rule
    # forced `none` onto the fleet's one SATA SSD (latitude), which is the
    # wrong choice there. HDD tuning (read-ahead + none, where the USB
    # bridge does its own queuing) stays per-host in nix-media's udev
    # rules.
  };
}
