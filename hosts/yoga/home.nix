{
  config,
  lib,
  pkgs,
  ...
}:
let
  homeDir = config.home.homeDirectory;

  xdgDirs = {
    desktop = "${homeDir}/Schreibtisch";
    documents = "${homeDir}/Dokumente";
    download = "${homeDir}/Downloads";
    music = "${homeDir}/Musik";
    pictures = "${homeDir}/Bilder";
    publicShare = "${homeDir}/public";
    templates = "${homeDir}/Vorlagen";
    videos = "${homeDir}/Videos";
  };

  extraBookmarks = [
    {
      path = "/mnt/nas";
      label = "NAS";
    }
  ];

  xdgBookmarks = [
    {
      path = xdgDirs.documents;
      label = "Dokumente";
    }
    {
      path = xdgDirs.download;
      label = "Downloads";
    }
    {
      path = xdgDirs.music;
      label = "Musik";
    }
    {
      path = xdgDirs.pictures;
      label = "Bilder";
    }
    {
      path = xdgDirs.videos;
      label = "Videos";
    }
    {
      path = "${homeDir}/nixos-config";
      label = "nixos-config";
    }
  ];

  allBookmarks = xdgBookmarks ++ extraBookmarks;

  mkGtkBookmarkLine =
    bookmark:
    let
      escapedPath = lib.replaceStrings [ " " ] [ "%20" ] bookmark.path;
    in
    "file://${escapedPath} ${bookmark.label}";

  gtkBookmarksText = lib.concatStringsSep "\n" (map mkGtkBookmarkLine allBookmarks) + "\n";

  # FluentBird userChrome theme (MIT, upstream rev pinned). Not an addon —
  # a plain CSS tree: userChrome.css @imports custom.css and references the
  # icon dirs by relative path, so the whole tree must sit in the profile's
  # chrome/ dir. custom.css is deliberately unmanaged: it is the theme's
  # runtime-tweaks file, editable live and persisted with the profile; the
  # @import no-ops while the file is absent. Linux gets no Windows-Mica
  # translucency (upstream README: untested there, otherwise functional).
  fluentbird = pkgs.fetchFromGitHub {
    owner = "Deathbyteacup";
    repo = "fluentbird";
    rev = "9364f2bc7334caa567d1f048c4c331424a9fead0";
    hash = "sha256-WYYKYp7AcFG/d7mi8BzpnCk5p6cqvzUdGsZsBa3BEts=";
  };
in
{
  imports = [
    ../../home
    ./opencode.nix
  ];

  config = {
    home = {
      stateVersion = "25.11";
      sessionPath = [ "${homeDir}/.local/bin" ];

      persistence."/persist" = {
        directories = [
          {
            directory = ".ssh";
            mode = "0700";
          }
          {
            directory = ".gnupg";
            mode = "0700";
          }
          # adb/fastboot RSA keypair (~/.android/adbkey) — the host's adb
          # setup (adbusers group + udev rule) is pointless without it:
          # unpersisted, every reboot regenerates the key and each phone
          # re-prompts "allow USB debugging?".
          {
            directory = ".android";
            mode = "0700";
          }
          {
            directory = ".config/sops/age";
            mode = "0700";
          }
          {
            directory = ".config/fish";
            mode = "0700";
          }
          {
            directory = ".config/dconf";
            mode = "0700";
          }

          {
            directory = ".local/share/fish";
            mode = "0700";
          }
          {
            directory = ".config/onlyoffice";
            mode = "0700";
          }
          # OnlyOffice data dir (recent-files/templates cache) next to the
          # config above — unpersisted, recents reset on root reset.
          {
            directory = ".local/share/onlyoffice";
            mode = "0700";
          }
          # zoxide's jump database (programs.zoxide, modules/core/shell.nix):
          # unpersisted, the directory history reset on every root wipe.
          {
            directory = ".local/share/zoxide";
            mode = "0700";
          }
          # GNOME Text Editor (org.gnome.TextEditor): drafts/ +
          # session.gvariant — unsaved-document drafts and the
          # restore-session state, lost on every root wipe without this.
          # A directory entry on purpose; the recently-used.xbel lesson
          # below is about single-FILE entries and atomic renames.
          {
            directory = ".local/share/org.gnome.TextEditor";
            mode = "0700";
          }
          # Desktop-split entries (audit 2026-11-26): papers + monitors.xml
          # have writers only under GNOME (desktop-gnome module / mutter),
          # the zcode launcher log only under niri (home/niri.nix).
        ]
        ++ lib.optionals (!config.desktop.niri.enable) [
          {
            directory = ".local/share/papers-signing";
            mode = "0700";
          }
        ]
        ++ lib.optionals config.desktop.niri.enable [
          # ZCode launcher log (home/niri.nix writes launcher.log here with
          # in-script rotation at 1 MiB) — post-mortem survives root reset.
          ".local/state/zcode"
        ]
        ++ [
          ".local/share/keyrings"
          ".config/mozilla/firefox"
          ".config/BraveSoftware/Brave-Browser"
          # Thunderbird (programs.thunderbird below): profile + mail store,
          # incl. logins.json/key4.db — credential-bearing, hence 0700.
          {
            directory = ".thunderbird";
            mode = "0700";
          }
          ".cache/thunderbird"
          # Noctalia (niri attr, home/noctalia.nix): the GUI settings layer
          # (~/.local/state/noctalia/settings.toml — wins over the Nix
          # config.toml, which is a store symlink and needs no entry),
          # wallpaper/palette caches, installed plugins. The niri config.kdl
          # itself is an HM store symlink, re-linked every boot.
          ".local/state/noctalia"
          ".cache/noctalia"
          ".local/share/noctalia"
          # Noctalia's GTK template output: the shell gsettings-selects
          # adw-gtk3(-dark) per mode flip and writes noctalia.css + the
          # @import carrier gtk.css into the GTK config dirs
          # (home/theme.nix pins adw-gtk3 as the settings.ini fallback).
          ".config/gtk-3.0"
          ".config/gtk-4.0"
          # ZCode (Electron AppImage): auth/session + workspace state.
          ".config/ZCode"
          # ZCode auth/history lives here, not in ~/.config/ZCode
          ".zcode"
          # Obsidian (Electron): vault registry + window state. The vault
          # itself lives in ~/Dokumente/Notes, persisted via the system-level
          # Dokumente entry in hosts/yoga/default.nix.
          ".config/obsidian"
          # Spotify (features.spotify): autologin blob + prefs live under
          # ~/.config/spotify; the client validates its session against
          # ~/.cache/spotify (storage.last-location) — wipe that and it
          # treats the device as new and asks for login despite the
          # persisted config blob.
          ".config/spotify"
          ".cache/spotify"
          # Nautilus (the file manager on the niri + GNOME attrs): view/sort preferences in
          # .config, starred files + metadata in .local/share — unpersisted,
          # both reset on every boot of the impermanence host.
          ".config/nautilus"
          ".local/share/nautilus"
          # Browser-imported certificates (NSS shared DB)
          ".pki/nssdb"
          ".local/state/wireplumber"

          ".local/share/applications"
        ];

        files = [
          ".oxrc"
          ".config/user-dirs.locale"
        ]
        # mutter's per-monitor layout (GNOME attrs only — on niri the
        # compositor config is an HM store symlink).
        ++ lib.optionals (!config.desktop.niri.enable) [
          ".config/monitors.xml"
        ];
        # NOT persisted: recently-used.xbel (audit 2026-11-18, removed
        # 2026-11-25). GTK apps save it atomically (temp file + rename),
        # which destroys both of impermanence's file methods — the boot
        # symlink gets replaced by a plain file and bind mounts reject
        # the rename — so the entry never actually persisted anything
        # (recents reset on every boot either way; see impermanence
        # issue #147). Stray files of this class are auto-migrated/backed
        # up by the persist-heal hook in modules/features/impermanence.nix.
      };
    };

    # ZCode rewrites ~/.local/share/applications/zcode.desktop on launch
    # (deep-link registration) to point at the raw extracted AppImage binary,
    # which only runs inside its bwrap FHS sandbox -> NixOS stub-ld failure.
    # Owning the file via xdg.desktopEntries makes it a read-only store
    # symlink the app cannot overwrite; it logs a registration error and
    # continues, while the wrapper-based Exec keeps working.
    xdg = {
      desktopEntries.zcode = {
        type = "Application";
        name = "ZCode";
        genericName = "ZCode Desktop App";
        # Single owner of this entry (shared by both yoga attrs): home/
        # niri.nix used to mkForce the exec on niri attrs, silently killing
        # any edit here (audit 2026-11-18). niri attrs route through the
        # un-maximize wrapper (zcode-unmax only exists where desktop.niri is
        # on); GNOME keeps the plain exec. %u — the only type is the
        # x-scheme-handler URL, spec form is lowercase.
        # --ozone-platform=wayland: the AppImage bundles stock Electron, which
        # ignores NIXOS_OZONE_WL (an nixpkgs-only convention) — without the
        # flag the app renders through XWayland (extra buffer copy per frame,
        # no fractional scaling). The .deb/.rpm ship the same Electron build,
        # so this flag is the only launch-time battery lever there is.
        exec =
          if config.desktop.niri.enable then
            "zcode-unmax --no-sandbox --ozone-platform=wayland %u"
          else
            "zcode --no-sandbox --ozone-platform=wayland %u";
        terminal = false;
        icon = "zcode";
        settings.StartupWMClass = "ZCode";
        mimeType = [ "x-scheme-handler/zcode" ];
        categories = [ "Development" ];
      };

      # obsidian:// handler for Remotely Save's OneDrive OAuth, which redirects
      # back through this scheme (remotely-save docs/linux.md + Obsidian URI
      # "Register Obsidian URI": Linux needs a real obsidian.desktop with
      # MimeType=x-scheme-handler/obsidian and Exec=... %u in a standard
      # applications dir). The mimeApps pin alone was not enough: it resolved
      # only via the per-user profile share in XDG_DATA_DIRS, left
      # ~/.local/share/applications without any obsidian.desktop, and the
      # mimeinfo.cache there was empty (update-desktop-database never ran) —
      # so Chromium/Brave, which read the desktop database, never saw the
      # handler. Note xdg.desktopEntries would NOT fix this: it installs into
      # the profile share, not the user applications dir. xdg.dataFile puts
      # the file exactly where the doc says, as a read-only store symlink
      # runtime self-registration cannot overwrite (same rationale as zcode
      # above); absolute Exec keeps portal-launched callbacks working even
      # with a minimal PATH. Built via makeDesktopItem so the entry is
      # validated at build time.
      dataFile."applications/obsidian.desktop".source =
        let
          entry = pkgs.makeDesktopItem {
            name = "obsidian";
            desktopName = "Obsidian";
            comment = "Knowledge base";
            exec = "${pkgs.obsidian}/bin/obsidian %u";
            icon = "obsidian";
            categories = [ "Office" ];
            mimeTypes = [ "x-scheme-handler/obsidian" ];
            extraConfig.StartupWMClass = "md.Obsidian";
          };
        in
        "${entry}/share/applications/obsidian.desktop";

      # Deep-link handlers folded into the HM-owned mimeapps.list, as one
      # attrset (statix: no repeated mimeApps keys; home/browsers.nix makes
      # the file a store symlink, so the runtimes' own writes of these
      # entries stop working — these pins are the declarative replacements).
      # Firefox already delegates obsidian:// to the system default
      # (handlers.json action 4 = useSystemDefault); the pin is what it
      # resolves through.
      #
      # Text pins (2026-11-28): OnlyOffice's desktop file claims the text/*
      # types, so gio's fallback landed there and the GUI "set as default"
      # could never persist against the store symlink. Everything text-like
      # goes to GNOME Text Editor; OnlyOffice keeps the office family (ooxml,
      # odf, rtf, iWork, visio, wps). Its text/* claims are also stripped in
      # modules/features/onlyoffice.nix so text/plain subtypes (json, nix,
      # sh, …) can't fall through to it. The added associations register
      # Text Editor for the types its desktop file doesn't advertise (it
      # only claims text/plain + x-zerosize).
      mimeApps =
        let
          textEditor = "org.gnome.TextEditor.desktop";
          # No video player is otherwise installed (totem is disabled with
          # gnome core-apps), so double-clicking a .mkv in Nautilus opened
          # nothing. mimeapps.list is a store symlink (see home/browsers.nix),
          # so the pin has to live here rather than in a GUI "set default".
          videoPlayer = "mpv.desktop";
        in
        {
          defaultApplications = {
            "x-scheme-handler/zcode" = [ "zcode.desktop" ];
            "x-scheme-handler/obsidian" = [ "obsidian.desktop" ];
            # Mail handler pins: mimeapps.list is a store symlink, so
            # Thunderbird's own "set as default" can never persist — these
            # lines are the declarative replacement (and the reason
            # mail.shell.checkDefaultClient is disabled below).
            "x-scheme-handler/mailto" = [ "thunderbird.desktop" ];
            "message/rfc822" = [ "thunderbird.desktop" ];
            "text/plain" = [ textEditor ];
            "text/markdown" = [ textEditor ];
            "text/csv" = [ textEditor ];
            "text/tab-separated-values" = [ textEditor ];
            "video/x-matroska" = [ videoPlayer ];
            "video/mkv" = [ videoPlayer ];
            "video/mp4" = [ videoPlayer ];
            "video/webm" = [ videoPlayer ];
            "video/x-msvideo" = [ videoPlayer ];
            "video/avi" = [ videoPlayer ];
            "video/mpeg" = [ videoPlayer ];
            "video/mp2t" = [ videoPlayer ];
            "video/quicktime" = [ videoPlayer ];
            "video/x-flv" = [ videoPlayer ];
            "video/x-ms-wmv" = [ videoPlayer ];
          };
          associations.added = {
            "x-scheme-handler/obsidian" = [ "obsidian.desktop" ];
            "text/markdown" = [ textEditor ];
            "text/csv" = [ textEditor ];
            "text/tab-separated-values" = [ textEditor ];
          };
        };

      userDirs = {
        enable = true;
        createDirectories = true;
        setSessionVariables = false;

        inherit (xdgDirs)
          desktop
          documents
          download
          music
          pictures
          publicShare
          templates
          videos
          ;
      };

      # mpv-unwrapped ships no config and mpv defaults to hwdec=no, i.e. CPU
      # decoding for every 1080p/HEVC file. auto-safe picks VA-API/Vulkan on
      # the AMD iGPU and falls back to software when a codec isn't supported.
      configFile."mpv/mpv.conf".text = "hwdec=auto-safe\n";
    };

    # Declarative bookmarks: derived from xdg.userDirs above. Nautilus
    # bookmark edits made at runtime land in *.backup files at the next
    # activation (HM re-plants the store symlink — the declarative list
    # wins); add entries to allBookmarks here instead.
    home.file.".config/gtk-3.0/bookmarks".text = gtkBookmarksText;
    home.file.".config/gtk-4.0/bookmarks".text = gtkBookmarksText;

    # XDG publicShare points at ~/public because the persisted directory
    # must have an ASCII name (systemd rejects non-ASCII mount-unit names —
    # ~/Öffentlich never persisted, journal: "not a valid unit name"). The
    # German path keeps working as a symlink into it.
    home.file."Öffentlich".source = config.lib.file.mkOutOfStoreSymlink "${homeDir}/public";

    # FluentBird (fluentbird source binding above) → Thunderbird profile.
    home.file.".thunderbird/default/chrome/userChrome.css".source = "${fluentbird}/userChrome.css";
    home.file.".thunderbird/default/chrome/Icons".source = "${fluentbird}/Icons";
    home.file.".thunderbird/default/chrome/Titlebar_Icons".source = "${fluentbird}/Titlebar_Icons";

    # Refresh the user desktop database after the obsidian.desktop entry
    # above is (re)linked: Chromium/Brave resolve protocol handlers through
    # mimeinfo.cache, not mimeapps.list, and nothing else on this system
    # regenerates it (desktop-file-utils is not in PATH otherwise).
    home.activation.obsidianDesktopDb = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      ${pkgs.desktop-file-utils}/bin/update-desktop-database "${config.xdg.dataHome}/applications"
    '';

    programs.thunderbird = {
      enable = true;

      # Same wrapper mechanism as programs.firefox.policies
      # (home/browsers.nix): a non-empty policies set overrides the package
      # with extraPolicies.
      policies.DisableTelemetry = true;

      profiles.default = {
        isDefault = true;
        settings = {
          # The "not the default mail client" prompt can never persist its
          # answer (mimeapps.list is a store symlink) — the mailto pin above
          # is the declarative replacement.
          "mail.shell.checkDefaultClient" = false;
          # FluentBird (home.file chrome entries above) is a userChrome
          # theme; without this pref Thunderbird ignores profile chrome
          # stylesheets entirely.
          "toolkit.legacyUserProfileCustomizations.stylesheets" = true;
        };
      };
    };

    browsers = {
      firefox.enable = true;
      brave.enable = true;
      # ONE --enable-features on purpose: Chromium keeps only the LAST
      # occurrence of a repeated switch, and the nixpkgs wrapper already
      # passes its own list (AcceleratedVideoDecodeLinuxGL,
      # AcceleratedVideoEncoder, WaylandWindowDecorations) BEFORE this one —
      # brave://gpu showed encoder + decorations silently dropped that way
      # (2026-11-25). This restates the wrapper's features plus ours, so the
      # merged list is what actually reaches Chromium. Decode itself is
      # default-on since Brave >= 1.85 (kept as insurance against a default
      # flip; software decode costs 3-6 W on the 680M).
      brave.extraCommandLineArgs = [
        "--enable-features=AcceleratedVideoDecodeLinuxGL,AcceleratedVideoEncoder,WaylandWindowDecorations,VaapiVideoDecodeLinuxGL"
      ];
    };

    # Monitor definitions for EVERY session attr: battery-refresh reads the
    # panel (head) on .#yoga and .#yoga-gnome alike, and home/niri.nix
    # renders one output block per entry. Option lives in
    # home/battery-refresh.nix. List ORDER matters: the head is the panel,
    # later entries are external outputs. Positions are LOGICAL pixels —
    # scale 2 halves them (panel: 3072x1920@2 = 1536x960 at 0,0).
    desktop.monitors = [
      {
        output = "eDP-1";
        mode = "3072x1920@120";
        position = "0x0";
        scale = "2";
      }
      {
        # Beihai M27-4K-144-C above the panel, centered. Matched by
        # make/model/serial — the "Make Model Serial" string from
        # `niri msg outputs` — NOT the connector name: the block follows
        # the physical monitor across USB-C port swaps (a port change
        # renamed DP-2 -> DP-1 and detached this block 2026-12-25).
        # Scale 1.5 -> 2560x1440 logical; panel midpoint x=768 minus
        # the half width 2560/2 = -512; y=-1440 sits it directly above.
        output = "Beihai Century Joint Innovation Technology Co.,Ltd M27-4K-144-C 0000000000000";
        mode = "3840x2160@144";
        position = "-512x-1440";
        scale = "1.5";
      }
    ];

    # 120 -> 60 Hz on battery (~0.5-1 W at light load, the panel's EDID has
    # a native 60 Hz timing for this mode). Enforces actual-vs-desired every
    # poll, so AC transitions AND compositor-side resets (hibernate resume,
    # reload) self-heal; never while the lid is closed or (GNOME) a monitor
    # is docked. VRR (enabled on the panel in home/niri.nix) adapts within
    # the selected mode on top.
    desktop.battery-refresh.enable = true;

    home.packages = [
      pkgs.zcode
      pkgs.obsidian
    ];
  };
}
