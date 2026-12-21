{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.features.onlyoffice;
in
{
  options.features.onlyoffice = {
    enable = lib.mkEnableOption "ONLYOFFICE Desktop Editors";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.onlyoffice-desktopeditors;
      description = "ONLYOFFICE Desktop Editors package to install.";
    };

    installCompatibilityFonts = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Install a minimal compatibility font for better substitution with
        Microsoft-oriented Office documents.
      '';
    };

    enableSharedFonts = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Nudge the shared repo font feature on with mkDefault. When disabled,
        this module stays silent and does not contribute any definition to
        features.fonts.enable.
      '';
    };

    cursorSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 64;
      description = ''
        XCURSOR_SIZE onlyoffice-desktopeditors is launched with, injected in
        its own .desktop wrapper. Deliberately NOT exported globally:
        environment.sessionVariables (/etc/profile) sources after the
        home.sessionVariables home/theme.nix picks, so a global export
        would beat its smaller XCURSOR_SIZE for the whole session and made
        the cursor oversized on the boot lock screen (live-verified
        2026-10-18 under the retired uwsm stack; the profile-after-
        session-vars ordering itself persists — audit 2026-11-18).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    features.fonts.enable = lib.mkIf cfg.enableSharedFonts (lib.mkDefault true);

    # The theme module (home/theme.nix) owns XCURSOR_SIZE for the session
    # (32 on yoga); the bigger ONLYOFFICE cursor is scoped to this app only.
    #
    # The upstream .desktop entry hardcodes the unwrapped store path in Exec
    # (main entry + all --new:* actions), so a plain symlinkJoin relink would
    # still exec the stock binary. Wrap the binary and rewrite the Exec lines
    # in a single derivation instead.
    environment.systemPackages =
      let
        bigCursor =
          pkgs.runCommand "onlyoffice-desktopeditors-cursor${toString cfg.cursorSize}"
            {
              nativeBuildInputs = [ pkgs.makeWrapper ];
              meta.mainProgram = "onlyoffice-desktopeditors";
            }
            ''
              mkdir -p $out/bin $out/share/applications
              makeWrapper ${cfg.package}/bin/onlyoffice-desktopeditors \
                $out/bin/onlyoffice-desktopeditors \
                --inherit-argv0 \
                --set XCURSOR_SIZE ${toString cfg.cursorSize}
              for d in ${cfg.package}/share/*; do
                [ "$(basename "$d")" = applications ] && continue
                ln -s "$d" "$out/share/$(basename "$d")"
              done
              for f in ${cfg.package}/share/applications/*.desktop; do
                # The Exec rewrite below is a no-op if upstream moves the
                # binary; fail the build instead of silently losing the
                # cursor sizing.
                if ! grep -Fq "${cfg.package}/bin/onlyoffice-desktopeditors" "$f"; then
                  echo "onlyoffice: $f no longer references ${cfg.package}/bin/onlyoffice-desktopeditors" >&2
                  exit 1
                fi
                # Strip the text/* MimeType claims (text/plain, text/markdown,
                # text/csv, text/tab-separated-values): OnlyOffice otherwise
                # wins gio's fallback for plain-text subtypes (json, nix, sh,
                # …) even where mimeapps.list pins a default. The text pins in
                # hosts/yoga/home.nix plus this strip keep everything
                # text-like in GNOME Text Editor; the office family stays.
                # -e on BOTH scripts is load-bearing: GNU sed permutes
                # arguments, so a bare leading script next to any later -e is
                # parsed as an input FILENAME and the build dies with
                # "sed: can't read s|…|g" (latent since the MimeType strip
                # landed in ed2cca2; first exercised 2026-11-28).
                sed \
                  -e "s|${cfg.package}/bin/onlyoffice-desktopeditors|$out/bin/onlyoffice-desktopeditors|g" \
                  -e '/^MimeType=/{s|text/[^;]*;||g}' \
                  "$f" > "$out/share/applications/$(basename "$f")"
              done
            '';
      in
      [
        bigCursor
      ];

    fonts.packages = lib.optionals cfg.installCompatibilityFonts [
      pkgs.liberation_ttf
    ];
  };
}
