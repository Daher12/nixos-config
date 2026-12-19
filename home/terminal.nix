{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.programs.terminal;

  # Nord subset — only the 5 values actually consumed by fzf.
  # No palette module, no hexToRgb, no validation machinery.
  nord = {
    nord0 = "#2E3440";
    nord1 = "#3B4252";
    nord3 = "#4C566A";
    nord4 = "#D8DEE9";
    nord9 = "#81A1C1";
  };

  # Rosé Pine (main) palette — single source for foot, fzf and the btop
  # theme (github.com/rose-pine/palette). Bare 6-digit hex: foot wants
  # RRGGBB WITHOUT a "#", fzf/btop WITH — interpolate accordingly.
  rosePine = {
    base = "191724";
    surface = "26233a";
    overlay = "403d52";
    highlightHigh = "524f67";
    muted = "6e6a86";
    subtle = "908caa";
    text = "e0def4";
    love = "eb6f92";
    gold = "f6c177";
    rose = "ebbcba";
    pine = "31748f";
    foam = "9ccfd8";
    iris = "c4a7e7";
  };

  # ONE flag decides the whole terminal stack: the niri attr runs Rosé
  # Pine across foot, fzf and btop (shell + GTK via home/noctalia.nix,
  # pushed on by the desktop-niri profile), while GNOME attrs keep Nord
  # across kitty, fzf and btop (main/dark variant only: the terminal
  # never follows light/dark). Every other host stays Nord; the Nord
  # values above are the ones they always had. (Was
  # desktop.noctalia.enable until 2026-12-19 — foot gated on niri while
  # fzf/btop followed noctalia, which would split the stack if the two
  # flags ever diverged.)
  rosePineTerminal = config.desktop.niri.enable;

  # fzf option-string roles, per palette. hl+/marker get rose/gold on
  # Rosé Pine for a touch of color; Nord keeps its single-accent mapping.
  fzfColors =
    if rosePineTerminal then
      {
        bg = "#${rosePine.base}";
        bgPlus = "#${rosePine.overlay}";
        spinner = "#${rosePine.iris}";
        hl = "#${rosePine.muted}";
        fg = "#${rosePine.text}";
        header = "#${rosePine.muted}";
        info = "#${rosePine.iris}";
        pointer = "#${rosePine.iris}";
        marker = "#${rosePine.gold}";
        fgPlus = "#${rosePine.text}";
        prompt = "#${rosePine.iris}";
        hlPlus = "#${rosePine.rose}";
      }
    else
      {
        bg = nord.nord0;
        bgPlus = nord.nord1;
        spinner = nord.nord9;
        hl = nord.nord3;
        fg = nord.nord4;
        header = nord.nord3;
        info = nord.nord9;
        pointer = nord.nord9;
        marker = nord.nord9;
        fgPlus = nord.nord4;
        prompt = nord.nord9;
        hlPlus = nord.nord9;
      };

  # fzf --color spec, keys spelled the way fzf expects them ("bg+" etc.);
  # rendered as one comma-joined --color=... value (2026-12-19: replaces
  # the printf-with-backslash-continuations in the fish init).
  fzfColorSpec = {
    "bg+" = fzfColors.bgPlus;
    "fg+" = fzfColors.fgPlus;
    "hl+" = fzfColors.hlPlus;
  }
  // {
    inherit (fzfColors)
      bg
      fg
      header
      hl
      info
      marker
      pointer
      prompt
      spinner
      ;
  };

  fzfOpts =
    "--color=" + lib.concatStringsSep "," (lib.mapAttrsToList (k: v: "${k}:${v}") fzfColorSpec);

  # foot needs the Mono cut spelled out (kitty resolves it from the
  # proportional family name itself); the shared fontSize/fontFamily
  # options below feed both terminals (2026-12-19: were kitty-only).
  footFontFamily =
    if lib.hasSuffix " Mono" cfg.fontFamily then cfg.fontFamily else "${cfg.fontFamily} Mono";

  # Rosé Pine (main) btop theme — values verbatim from upstream
  # github.com/rose-pine/btop (rose-pine.theme, MIT), hexes interpolated
  # from rosePine above. Delivered via HM's programs.btop.themes
  # (~/.config/btop/themes/rose-pine.theme): btop's color_theme matches
  # only FILENAMES inside its theme dirs — an absolute store path in
  # color_theme silently fell back to the Default theme (proven against
  # btop 1.4.8's Theme::setTheme + a live strace on yoga, 2026-12-19:
  # the previous full-path setting never actually loaded). btop 1.4.8
  # ships no rose-pine theme (nord is the only one of the pair in
  # share/btop/themes).
  rosePineBtopTheme = ''
    # Main background, empty for terminal default, need to be empty if you want transparent background
    theme[main_bg]="#${rosePine.base}"
    # Base

    # Main text color
    theme[main_fg]="#${rosePine.text}"
    # Text

    # Title color for boxes
    theme[title]="#${rosePine.subtle}"
    # Subtle

    # Highlight color for keyboard shortcuts
    theme[hi_fg]="#${rosePine.text}"
    # Text

    # Background color of selected item in processes box
    theme[selected_bg]="#${rosePine.highlightHigh}"
    # HL High

    # Foreground color of selected item in processes box
    theme[selected_fg]="#${rosePine.gold}"
    # Gold

    # Color of inactive/disabled text
    theme[inactive_fg]="#${rosePine.overlay}"
    # HL Med

    # Color of text appearing on top of graphs, i.e uptime and current network graph scaling
    theme[graph_text]="#${rosePine.foam}"
    # Foam

    # Background color of the percentage meters
    theme[meter_bg]="#${rosePine.foam}"
    # Foam

    # Misc colors for processes box including mini cpu graphs, details memory graph and details status text
    theme[proc_misc]="#${rosePine.iris}"
    # Iris

    # Cpu box outline color
    theme[cpu_box]="#${rosePine.rose}"
    # Rose

    # Memory/disks box outline color
    theme[mem_box]="#${rosePine.pine}"
    # Pine

    # Net up/down box outline color
    theme[net_box]="#${rosePine.iris}"
    # Iris

    # Processes box outline color
    theme[proc_box]="#${rosePine.love}"
    # Love

    # Box divider line and small boxes line color
    theme[div_line]="#${rosePine.muted}"
    # Muted

    # Temperature graph colors
    theme[temp_start]="#${rosePine.rose}"
    # Rose
    theme[temp_mid]="#${rosePine.gold}"
    # Gold
    theme[temp_end]="#${rosePine.love}"
    # Love

    # CPU graph colors
    theme[cpu_start]="#${rosePine.gold}"
    # Gold
    theme[cpu_mid]="#${rosePine.rose}"
    # Rose
    theme[cpu_end]="#${rosePine.love}"
    # Love

    # Mem/Disk free meter
    # all love
    theme[free_start]="#${rosePine.love}"
    theme[free_mid]="#${rosePine.love}"
    theme[free_end]="#${rosePine.love}"

    # Mem/Disk cached meter
    # all iris
    theme[cached_start]="#${rosePine.iris}"
    theme[cached_mid]="#${rosePine.iris}"
    theme[cached_end]="#${rosePine.iris}"

    # Mem/Disk available meter
    # all pine
    theme[available_start]="#${rosePine.pine}"
    theme[available_mid]="#${rosePine.pine}"
    theme[available_end]="#${rosePine.pine}"

    # Mem/Disk used meter
    # all rose
    theme[used_start]="#${rosePine.rose}"
    theme[used_mid]="#${rosePine.rose}"
    theme[used_end]="#${rosePine.rose}"

    # Download graph colors
    # Pine for start, foam for the rest
    theme[download_start]="#${rosePine.pine}"
    theme[download_mid]="#${rosePine.foam}"
    theme[download_end]="#${rosePine.foam}"

    # Upload graph colors
    theme[upload_start]="#${rosePine.rose}"
    # Rose for start
    theme[upload_mid]="#${rosePine.love}"
    # Love for mid and end
    theme[upload_end]="#${rosePine.love}"

    # Process box color gradient for threads, mem and cpu usage
    theme[process_start]="#${rosePine.pine}"
    # Pine
    theme[process_mid]="#${rosePine.foam}"
    # Foam for mid and end
    theme[process_end]="#${rosePine.foam}"
  '';
in
{
  options.programs.terminal = {
    # Shared terminal font (both terminals — foot appends the " Mono"
    # cut, kitty uses the family as-is). 2026-12-19: lifted from
    # programs.terminal.kitty.*, which only reached kitty while foot
    # hardcoded its font.
    fontSize = lib.mkOption {
      type = lib.types.int;
      default = 11;
      description = "Font size";
    };

    fontFamily = lib.mkOption {
      type = lib.types.str;
      default = "CaskaydiaCove Nerd Font";
      description = "Font family";
    };

    foot = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable foot as the niri-session terminal (still gated on desktop.niri.enable)";
      };
    };

    kitty = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable Kitty terminal (single-instance wrapped)";
      };
    };

    fish = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable Fish shell";
      };
    };

    utilities = {
      btop = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable btop system monitor";
      };

      fastfetch = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable fastfetch system info";
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.kitty.enable && !config.desktop.niri.enable) {
      # The default terminal of the GNOME hosts (yoga-gnome, latitude).
      # On the niri host foot replaced it entirely (2026-11-08, foot trial
      # won); this gate keeps kitty out of that attr.
      # Single-instance wrap:
      # --single-instance is CLI-only (no kitty.conf equivalent), and it is the
      # startup-time tweak — the first launch pays the full cost (GL init,
      # embedded Python), every later `kitty` just IPCs the running instance and
      # opens a new window near-instantly. Caveats: a running instance keeps its
      # loaded config until reload (ctrl+shift+f5) or restart, so rebuilds don't
      # hot-apply; all windows share one process, so a crash takes them all.
      programs.kitty = {
        enable = true;
        package = pkgs.symlinkJoin {
          name = "kitty-single-instance";
          paths = [ pkgs.kitty ];
          buildInputs = [ pkgs.makeWrapper ];
          postBuild = ''
            wrapProgram $out/bin/kitty --add-flags "--single-instance"
          '';
        };
        # Colors: static Nord from kitty-themes. Kitty deliberately does
        # NOT follow light/dark mode (2026-09-30: a bright terminal feels
        # wrong): the shell flips via the sun schedule, the terminal stays
        # dark. HM writes the themeFile include BEFORE `settings` (order 520 vs
        # 540), so `settings` colors would win over a theme regardless.
        # (This block only evaluates on the GNOME hosts — the niri
        # host runs foot — so the former Rosé Pine branches for the
        # noctalia attr were dead and were removed 2026-11-08.)
        themeFile = "Nord";
        settings = {
          font_family = cfg.fontFamily;
          font_size = cfg.fontSize;
          hide_window_decorations = "yes";
          shell = "fish --login --interactive";
          scrollback_lines = 10000;
          update_check_interval = 0;
          # pts, not px: 12pt ≈ 16px at this DPI. Without padding the
          # prompt glyphs sit under the rounded corners and get clipped.
          window_padding_width = 12;
          # GNOME generations (latitude, yoga-gnome): 0.93, mutter has no
          # blur. (The former "niri host draws fully opaque" branch was
          # dead — kitty never evaluates on the niri attr.)
          background_opacity = "0.93";
        };
      };
    })

    # FOOT — THE terminal of the niri host (foot trial won over kitty
    # 2026-11-08; kitty is absent from this attr, see the kitty gate above).
    # Why foot: lightest Wayland terminal class (~15-40MB vs kitty's
    # ~150-300MB), `--server` daemon = instant window open (Mod+T spawns
    # footclient, home/niri.nix), best-in-class fractional-scale and damage
    # handling at 120Hz. Trade-offs: no ligatures, plain foot.ini.
    # Theming: Rosé Pine main palette from the shared rosePine attrset
    # above (the same hexes feed fzf + btop; the kitty block on the GNOME
    # attrs uses Nord), same font; foot
    # draws FULLY OPAQUE and sits under the compositor rule in
    # home/niri.nix (opacity 0.75 + xray blur) — user picked full frost
    # after trialing plain client-side translucency. Known trade-off:
    # niri's focus-keyed frost sampling (pixel-proven 2026-11-07) applies
    # to foot identically — visible only when comparing two windows in
    # different focus states.
    #
    # foot 1.27 key facts (validated against `foot --check-config` of the
    # live binary — never write foot config from memory):
    # - cursor COLORS = `cursor` in [colors-dark], TWO RRGGBB values
    #   `<text> <block>` (the man page's example mislabels the order; its
    #   formal definition is authoritative). No `cursor-text` key; the
    #   [cursor] section only styles shape/blink/thickness.
    # - transparency = [colors-dark] `alpha` (0-1 float; `alpha-mode
    #   default` = only default-bg cells translucent, kitty's per-cell
    #   model). Colors are strict RRGGBB — hex-alpha suffixes REJECTED.
    # - palette section is [colors-dark] ([colors] deprecated, warns per
    #   key).
    # - `dpi-aware=no` = font size in LOGICAL px (kitty parity); foot's
    #   default `auto` sizes pt against physical DPI — 2x too tall at this
    #   panel's scale 2.
    (lib.mkIf (config.desktop.niri.enable && cfg.foot.enable) {
      programs.foot = {
        enable = true;

        # One daemon, instant client windows (`footclient`, wired as the
        # Mod+T spawn target — home/niri.nix).
        server.enable = true;

        settings = {
          main = {
            # Shared font options (programs.terminal.fontSize/fontFamily);
            # foot needs the Mono cut spelled out (see footFontFamily).
            font = "${footFontFamily}:size=${toString cfg.fontSize}";
            shell = "fish --login --interactive";
            # Kitty parity: font size in LOGICAL pixels. foot's default
            # `dpi-aware=auto` resolves pt against physical DPI — at this
            # panel's scale 2 that renders the font ~2x too tall.
            dpi-aware = "no";
            # pts-vs-px note from kitty applies: generous pad so prompt
            # glyphs clear the rounded corners.
            pad = "12x12";
          };

          scrollback.lines = 10000;

          # Rosé Pine main — from the shared rosePine attrset (foot's own
          # palette; the kitty block above uses Nord on the GNOME attrs).
          # Foot draws FULLY OPAQUE: the frost +
          # transparency are compositor-owned, identical to kitty (the
          # kitty/foot window rule in home/niri.nix sets `opacity 0.75` +
          # xray blur) — one render stack for both terminals. User picked
          # full frost over plain translucency 2026-11-07; the known
          # trade-off (niri's focus-keyed frost sampling, pixel-proven
          # rounds 5-8) applies to foot the same as kitty.
          colors-dark = {
            foreground = rosePine.text;
            background = rosePine.base;
            selection-foreground = rosePine.text;
            selection-background = rosePine.overlay;
            urls = rosePine.iris;
            # Man-page order: <text-foreground> <cursor-block> (formal
            # definition; the page's own example mislabels it). Kitty
            # parity: dark 524f67 block, light e0def4 text.
            cursor = "${rosePine.text} ${rosePine.highlightHigh}";
            regular0 = rosePine.surface;
            regular1 = rosePine.love;
            regular2 = rosePine.pine;
            regular3 = rosePine.gold;
            regular4 = rosePine.foam;
            regular5 = rosePine.iris;
            regular6 = rosePine.rose;
            regular7 = rosePine.text;
            bright0 = rosePine.muted;
            bright1 = rosePine.love;
            bright2 = rosePine.pine;
            bright3 = rosePine.gold;
            bright4 = rosePine.foam;
            bright5 = rosePine.iris;
            bright6 = rosePine.rose;
            bright7 = rosePine.text;
          };
        };
      };
    })

    (lib.mkIf cfg.fish.enable {
      programs.fish = {
        enable = true;

        # update-safe wrapper: `nus <host> [test|boot|switch|build-only]
        # [--pin <input>]`. Lives in the shared home so BOTH laptops have it
        # (was yoga-only until 2026-10-19); nix-media (headless, git-only HM)
        # calls the script by path.
        functions.nus = ''
          "$HOME/nixos-config/scripts/update-safe" $argv
        '';

        interactiveShellInit = ''
          set -g fish_greeting

          # Nix-built FZF_DEFAULT_OPTS (2026-12-19, was a printf with
          # backslash continuations + trailing whitespace).
          set -gx FZF_DEFAULT_OPTS '${fzfOpts}'
        '';

        plugins = [
          {
            name = "hydro";
            inherit (pkgs.fishPlugins.hydro) src;
          }
          {
            name = "fzf-fish";
            inherit (pkgs.fishPlugins.fzf-fish) src;
          }
          {
            name = "done";
            inherit (pkgs.fishPlugins.done) src;
          }
        ];
      };
    })

    (lib.mkIf cfg.utilities.btop {
      programs.btop = {
        enable = true;
        # nord ships with btop (share/btop/themes) — matches the terminal,
        # bat and GNOME-host palette. On the niri host color_theme selects
        # the vendored Rosé Pine theme written by themes below
        # (btop 1.4.8 ships no rose-pine theme; see rosePineBtopTheme for
        # why the theme FILE is required — color_theme alone can't take a
        # store path). Noctalia's own btop template output (noctalia.theme)
        # stays unused — btop.conf is a read-only HM symlink it cannot
        # rewrite.
        themes = lib.mkIf rosePineTerminal {
          rose-pine = rosePineBtopTheme;
        };
        settings.color_theme = if rosePineTerminal then "rose-pine" else "nord";
      };
    })

    (lib.mkIf cfg.utilities.fastfetch {
      programs.fastfetch = {
        enable = true;
        package = pkgs.fastfetch-unwrapped;
      };
    })

    {
      programs.eza = {
        enable = true;
        git = true;
      };

      programs.bat = {
        enable = true;
        # Nord everywhere — bat 0.26.1 ships no Rose Pine theme, so the
        # Rosé Pine sync stops at the terminal/fzf/btop layer on the niri
        # host. Revisit on a bat bump that adds it.
        config.theme = "Nord";
      };
    }

    {
      programs.fzf = {
        enable = true;
        # All shell integrations off on purpose: the fish side is handled by
        # the fzf-fish plugin + the Nix-built FZF_DEFAULT_OPTS above
        # (leaving the module default true would inject a SECOND fish init
        # snippet); zsh stays integration-free. The module just owns the
        # binary declaratively (audit 2026-11-18 — was a bare
        # home.packages entry).
        enableBashIntegration = false;
        enableZshIntegration = false;
        enableFishIntegration = false;
      };

      home.packages = [
        pkgs.dust
        pkgs.duf
        pkgs.procs
        pkgs.rsync
        pkgs.ripgrep
        pkgs.fd
        pkgs.sd
        pkgs.jq
        pkgs.ox
        # grc/nvd/nix-output-monitor dropped 2026-12-19: grc's fish plugin
        # was never wired (the bare binary colorizes nothing), and nh 4.5.2
        # ships its own diffing (dix) + build monitor (rom) — nvd/nom are
        # dead weight.
        pkgs.nh
        pkgs.p7zip
        pkgs.unzip
      ];
    }
  ];
}
