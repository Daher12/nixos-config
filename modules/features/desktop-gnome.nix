{
  config,
  lib,
  pkgs,
  mainUser,
  ...
}:

let
  cfg = config.features.desktop-gnome;
in
{
  options.features.desktop-gnome = {
    enable = lib.mkEnableOption "GNOME desktop environment";

    autoLogin = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Enable GDM automatic login. Note: GDM starts the GNOME session
        unlocked; unlike the niri profile there is no lock-screen gate.
        No password is typed either, so the login keyring stays locked and
        apps keeping secrets in it (browsers, NetworkManager) will prompt to
        unlock it unless its password is empty.
      '';
    };

    autoLoginUser = lib.mkOption {
      type = lib.types.str;
      default = mainUser;
      description = "User to automatically log in";
    };

    experimentalFeatures = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      # Mutter 50.6 only recognizes kms-modifiers and autoclose-xwayland;
      # the old scale-monitor-framebuffer / xwayland-native-scaling names
      # are gone (fractional scaling is default now) and only produced
      # "Unknown experimental feature" warnings.
      description = "Mutter experimental features (Mutter 50: kms-modifiers, autoclose-xwayland)";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = cfg.autoLogin -> cfg.autoLoginUser != "";
            message = "autoLoginUser must be set when autoLogin is enabled";
          }
          # No assertion possible here: a missing home-manager module fails
          # option merge ("home-manager.users does not exist") before
          # assertions run. The HM import is unconditional via mkHost.
          {
            assertion = !config.features.desktop-niri.enable;
            message = "features.desktop-gnome and features.desktop-niri are mutually exclusive — switch via the flake attrs (yoga = niri, yoga-gnome = GNOME)";
          }
        ];

        services = {
          # xkb.layout comes from modules/core/locale.nix (de, fleet-wide —
          # console.useXkbConfig derives the VT keymap from it).
          xserver = {
            enable = lib.mkDefault true;
            excludePackages = [ pkgs.xterm ];
          };

          displayManager = {
            gdm = {
              enable = true;
            };
            autoLogin = lib.mkIf cfg.autoLogin {
              enable = true;
              user = cfg.autoLoginUser;
            };
          };

          desktopManager.gnome.enable = true;

          gnome = {
            games.enable = false;
            core-apps.enable = false;
            tinysparql.enable = false;
            localsearch.enable = false;
            # evolution-data-server needs mkForce: upstream uses bare `true` (not mkDefault)
            evolution-data-server.enable = lib.mkForce false;
            gnome-online-accounts.enable = false;
            gnome-browser-connector.enable = false;
            # gnome-keyring.enable not set: true is the upstream GNOME default.
          };

          # NOT redundant: the upstream GNOME module does NOT add g-s-d's
          # udev rules on this nixpkgs rev — the snapshot proof caught the
          # removal (udevPkgs lost gnome-settings-daemon, 2026-11-26).
          udev.packages = [ pkgs.gnome-settings-daemon ];
        };

        # No PAM line needed: the gdm-* PAM services take their keyring rules
        # from security.pam.services.login.enableGnomeKeyring, which upstream's
        # gnome-keyring module already sets. GDM only accepts "gdm-*" service
        # names, so a bare `gdm` service is never consulted.

        environment = {
          # With core-apps.enable = false above, the only GNOME packages
          # still auto-installed that we do NOT want are gnome-tour and
          # gnome-user-docs (they ride the core-shell block, which is
          # always on). The old list also excluded epiphany/geary/totem/
          # gnome-photos/gedit/cheese/seahorse/calendar/maps/etc. — all of
          # those come from core-apps (disabled) or are no longer installed
          # by the module at all, so their exclude entries were no-ops
          # (verified against the gnome module at the locked nixpkgs rev,
          # 2026-10-24). The systemPackages re-adds below (calculator,
          # text-editor, papers, nautilus, loupe, file-roller) are LIVE:
          # core-apps is what provided them, and 26.05 folded the old
          # core-utilities option into it.
          gnome.excludePackages = [
            pkgs.gnome-tour
            pkgs.gnome-user-docs
          ];

          systemPackages = [
            pkgs.nautilus
            pkgs.file-roller
            pkgs.gnome-tweaks
            pkgs.loupe
            pkgs.wl-clipboard
            pkgs.gnome-text-editor
            pkgs.gnome-calculator
            pkgs.gnome-themes-extra
            pkgs.gnomeExtensions.user-themes
            pkgs.gnomeExtensions.blur-my-shell
            pkgs.papers
          ];
        };

        # programs.dconf.enable not set: true is the upstream GNOME default.
      }

      {
        home-manager.users.${mainUser}.dconf.settings = {
          "org/gnome/mutter" = {
            experimental-features = cfg.experimentalFeatures;
          };
        };
      }
    ]
  );
}
