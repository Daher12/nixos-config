{
  config,
  lib,
  ...
}:

let
  cfg = config.browsers;
in
{
  options.browsers = {
    firefox = {
      enable = lib.mkEnableOption "Firefox";

      extensions = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [
          "uBlock0@raymondhill.net"
          "{446900e4-71c2-419f-a6a7-df9c091e268b}"
        ];
        description = "Firefox extension addon IDs";
      };

      extraSettings = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        description = "Additional Firefox preferences";
      };
    };

    brave = {
      enable = lib.mkEnableOption "Brave";

      extensions = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        # "CNL Decryptor" (hfmolcaikbnbminafcmeiejglbeelilh) was removed
        # 2026-12-05: superseded by the local cnl2 listener (home/cnl2.nix)
        # — one less extension in the browser fingerprint.
        default = [ ];
        description = "Chrome Web Store extension IDs";
      };

      extraCommandLineArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Additional command line arguments";
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.firefox.enable {
      programs.firefox = {
        enable = true;
        configPath = "${config.xdg.configHome}/mozilla/firefox";

        policies = {
          DisablePocket = true;
          DisableTelemetry = true;
          DisableFirefoxStudies = true;
          DontCheckDefaultBrowser = true;

          ExtensionSettings = builtins.listToAttrs (
            map (ext: {
              name = ext;
              value = {
                install_url = "https://addons.mozilla.org/firefox/downloads/latest/${ext}/latest.xpi";
                installation_mode = "force_installed";
              };
            }) cfg.firefox.extensions
          );
        };

        profiles.default = {
          id = 0;
          isDefault = true;

          settings = {
            "browser.startup.homepage" = "about:blank";
            "browser.search.region" = "DE";
            "intl.accept_languages" = "de-DE,de,en-US,en";
          }
          // cfg.firefox.extraSettings;
        };
      };

      # Default-browser pin. HM owns ~/.config/mimeapps.list as a store
      # symlink: Brave's runtime write attempts fail, and the default
      # survives reboots without a persistence entry. Changing the default
      # browser is a flake edit from now on. PDF/image mimes stay unpinned
      # (Brave's desktop files claim them; previous behavior kept).
      xdg.mimeApps = {
        enable = true;
        defaultApplications = {
          "text/html" = [ "firefox.desktop" ];
          "text/xml" = [ "firefox.desktop" ];
          "application/xhtml+xml" = [ "firefox.desktop" ];
          "x-scheme-handler/http" = [ "firefox.desktop" ];
          "x-scheme-handler/https" = [ "firefox.desktop" ];
        };
      };
    })

    (lib.mkIf cfg.brave.enable {
      programs.brave = {
        enable = true;

        extensions = map (id: { inherit id; }) cfg.brave.extensions;

        # --password-store=basic is deliberate: under greetd autologin
        # gnome-keyring isn't reliably unlocked before Brave starts, which
        # blocks saved-logins autofill behind a keyring prompt. "basic"
        # keeps passwords inside the (persisted) Brave profile dir instead.
        # The keyring-before-browser ordering question was settled
        # 2026-11-19 the other way (empty default-keyring password, see
        # modules/features/desktop-niri.nix); Brave stays on basic —
        # profile-local passwords are the wanted behavior regardless.
        #
        # --no-default-browser-check: Brave otherwise prompts (and sometimes
        # succeeds silently) at startup. Backed up by the Firefox mimeApps
        # pin above and DefaultBrowserSettingEnabled=false in
        # modules/features/brave.nix.
        commandLineArgs = lib.unique (
          [
            "--password-store=basic"
            "--no-default-browser-check"
          ]
          ++ cfg.brave.extraCommandLineArgs
        );
      };
    })
  ];
}
