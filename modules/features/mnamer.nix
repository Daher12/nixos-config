{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.features.mnamer;

  inherit (cfg)
    batch
    recurse
    lower
    scene
    verbose
    language
    ignore
    mask
    replaceBefore
    replaceAfter
    extraSettings
    ;

  inherit (cfg.paths)
    downloads
    movies
    shows
    kinderMovies
    kinderShows
    ;

  inherit (cfg.formats)
    movie
    episode
    ;

  resolvedPackage =
    if cfg.package != null then
      cfg.package
    else
      let
        rootPkg = lib.attrByPath [ "mnamer" ] null pkgs;
      in
      if rootPkg != null then rootPkg else lib.attrByPath [ "python3Packages" "mnamer" ] null pkgs;

  json = pkgs.formats.json { };

  # One generator, four configs (safe + guess per lane). Per-lane
  # differences: the destination pair, the episode metadata provider
  # (episodeApi/kinderEpisodeApi, both defaulting to tvmaze — TvDb v3
  # search went 404 upstream ~2026-11), and a lane-specific ignore entry:
  # the MAIN config
  # excludes the kinder subtree (mnamer matches ignore regexes against the
  # full absolute path), so a main-lane import can never pull kids titles
  # into movies/shows even when the kinder import is declined or only
  # partially matched. The kinder config must not carry the exclusion.
  mkSettings =
    {
      movieDirectory,
      episodeDirectory,
      episodeApi,
      laneIgnore,
      noGuess ? cfg.noGuess,
    }:
    json.generate "mnamer.json" (
      {
        inherit
          batch
          recurse
          lower
          scene
          verbose
          language
          mask
          ;

        # RHS `ignore` is the let-bound option value (attrset is not rec).
        ignore = ignore ++ cfg.extraIgnore ++ laneIgnore;

        no_overwrite = cfg.noOverwrite;
        no_guess = noGuess;

        episode_api = episodeApi;

        movie_directory = movieDirectory;
        episode_directory = episodeDirectory;

        movie_format = movie;
        episode_format = episode;

        replace_before = replaceBefore;
        replace_after = replaceAfter;
      }
      # Merge INSIDE json.generate: onto the settings attrset, not onto the
      # returned derivation. The old `generate … { … } // extraSettings`
      # parsed as `(generate … { … }) // extraSettings` — it still coerced
      # to the same store path, so it eval'd fine while extraSettings
      # silently never reached the file content.
      // extraSettings
    );

  settingsFile = mkSettings {
    movieDirectory = movies;
    episodeDirectory = shows;
    inherit (cfg) episodeApi;
    laneIgnore = [
      # Kinder sub-lane exclusion for the main config (see mkSettings).
      ".*/kinder/.*"
    ];
  };

  kinderSettingsFile = mkSettings {
    movieDirectory = kinderMovies;
    episodeDirectory = kinderShows;
    episodeApi = cfg.kinderEpisodeApi;
    laneIgnore = [ ];
  };

  # Guess configs: identical to the lane configs except no_guess=false, so
  # mnamer's batch fallback (filename-parsed metadata when a lookup returns
  # zero hits) is active. They drive the overview's ALWAYS-ON guess pass:
  # the table shows what a guess would name each no-hit file, and a file
  # moves under a guessed name ONLY when its fix card is answered `g` —
  # unattended guessing is what created the junk library entries, so it
  # stays behind an explicit answer.
  guessSettingsFile = mkSettings {
    movieDirectory = movies;
    episodeDirectory = shows;
    inherit (cfg) episodeApi;
    laneIgnore = [
      ".*/kinder/.*"
    ];
    noGuess = false;
  };

  kinderGuessSettingsFile = mkSettings {
    movieDirectory = kinderMovies;
    episodeDirectory = kinderShows;
    episodeApi = cfg.kinderEpisodeApi;
    laneIgnore = [ ];
    noGuess = false;
  };

  # Review tool: readFile keeps the Python free of Nix-escaping (same
  # pattern as hosts/nix-media's zsh files). Parsed contract targets
  # mnamer 2.6.0 — see the script's header comment.
  reviewScript = pkgs.writeText "mnamer-review.py" (builtins.readFile ./mnamer-review.py);

  # Lane descriptors for mnamer-review.py: NAME:DIR:CONFIG:EPISODE_API:GUESS_CONFIG
  mainLane = "main:${downloads}:${settingsFile}:${cfg.episodeApi}:${guessSettingsFile}";
  kinderLane = "kinder:${downloads}/kinder:${kinderSettingsFile}:${cfg.kinderEpisodeApi}:${kinderGuessSettingsFile}";

  mnamerTools = pkgs.writeShellApplication {
    name = "mnamer-tools";
    runtimeInputs = [
      resolvedPackage
      pkgs.coreutils
      pkgs.python3
    ];
    text = ''
            set -euo pipefail

            # The three interactive verbs ride the review script; the only
            # difference is the lane set + mode. mnamer itself stays on PATH
            # as the raw escape hatch (--id-* directives, one file per run).
            rev=(python3 ${reviewScript} --mnamer ${lib.getExe resolvedPackage})

            case "''${1-}" in
              overview)
                shift
                exec "''${rev[@]}" --lane ${lib.escapeShellArg mainLane} "$@"
                ;;

              kinder-overview)
                shift
                exec "''${rev[@]}" --lane ${lib.escapeShellArg kinderLane} "$@"
                ;;

              review)
                shift
                exec "''${rev[@]}" --mode review \
                  --lane ${lib.escapeShellArg mainLane} \
                  --lane ${lib.escapeShellArg kinderLane} \
                  "$@"
                ;;

              *)
                cat <<'EOF'
      Usage:
        mnamer-tools overview         # main lane
        mnamer-tools kinder-overview  # kinder sub-lane
        mnamer-tools review           # both lanes: only your picks move

      Table of the lane, then ONE FIX card per decision — a single file,
      or every episode of one series that needs one (mnamer's match looks
      suspicious, no provider hit with a filename guess, no hit at all):
      researched top-3 matches, g = the filename guess, i = a typed id,
      n = number "Yakari 01"-style files into SxxExx episode names (also
      season-less episode files: you pick the season, the file's own
      number stays the episode; mnamer's name match on the new names is
      then SHOWN on the card — k accepts it, a candidate or typed id pins
      the right show), k = keep mnamer's match, Enter = leave in the lane,
      q = leave the rest. Series picks preview and move ALL their episodes
      in ONE mnamer run. Every pick is --test-previewed before it counts.
      ONE y/N imports the confirmed rows + your picks; review never
      imports confirmed rows — only your picks move. Guesses move a file
      only when its card is answered g. mnamer 2.6.0 crashes on some file
      and folder names (its parser rejects language codes guessit reads
      out of the path); such files get a card that names the cause and
      the fix instead of a dead id prompt. The raw escape hatch is the
      bare mnamer binary (--id-* directives, one file per invocation).

        --no-prompt   overview only: table + would-import summary, move
                      nothing, ask nothing
        --no-suggest  review only: table only, no provider searches
        --ascii       pure-ASCII glyphs
      Exit: 0 ran or nothing to do · 3 declined at the prompt · 1 mnamer
            failure · 130 interrupted
      EOF
                exit 1
                ;;
            esac
    '';
  };
in
{
  options.features.mnamer = {
    enable = lib.mkEnableOption "mnamer media organization tooling";

    package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "mnamer package to use. If null, try pkgs.mnamer then pkgs.python3Packages.mnamer.";
    };

    batch = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run mnamer in batch mode.";
    };

    recurse = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Search recursively in the source directory.";
    };

    lower = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Lowercase generated names.";
    };

    scene = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Use scene-style dot-separated naming.";
    };

    verbose = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable verbose mnamer output.";
    };

    noOverwrite = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Do not overwrite existing destination files.";
    };

    # Safe by default (2026-11-21): mnamer's batch mode FALLS BACK to
    # filename-parsed metadata when a lookup returns zero hits — with
    # no_guess=false that moved unmatched files into the libraries under
    # guessed names (the junk-folder incident). true skips them in place
    # instead; the overview lists them for fix cards.
    noGuess = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Skip files without metadata hits instead of renaming them from parsed filenames.";
    };

    # Episode providers: TvMaze (mnamer's default) sends no language
    # parameter and is not localized — its catalog is English-primary, so
    # German-named kids releases ("Feuerwehrmann.Sam…") find zero hits…
    # except via TvMaze's alias search, which catches some titles
    # ("Bob der Baumeister" → "Bob the Builder"). TVDb WAS the German
    # option (language=de search) but its v3 /search/series went 404
    # (~2026-11, probed live; v4 rejects mnamer's bundled key) — TvDb
    # search is dead in mnamer 2.6, so both lanes ride TvMaze for
    # auto-match and the German series residue flows to `mnamer-tools
    # review`, whose suggestions search TMDb-tv (language=de, alive) and
    # resolve ids for either provider.
    episodeApi = lib.mkOption {
      type = lib.types.enum [
        "tvdb"
        "tvmaze"
      ];
      default = "tvmaze";
      description = "Episode metadata provider for the main lane (config key episode_api).";
    };

    kinderEpisodeApi = lib.mkOption {
      type = lib.types.enum [
        "tvdb"
        "tvmaze"
      ];
      default = "tvmaze";
      description = "Episode metadata provider for the kinder lane — TvMaze (alias search, alive); TvDb search is dead upstream, German residue goes through review.";
    };

    language = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "de";
      example = "de";
      description = "Language used for metadata lookup and templating.";
    };

    paths = {
      downloads = lib.mkOption {
        type = lib.types.str;
        default = "/mnt/storage/downloads";
        description = "Source directory containing unsorted media.";
      };

      movies = lib.mkOption {
        type = lib.types.str;
        default = "/mnt/storage/movies";
        description = "Destination movie library path.";
      };

      shows = lib.mkOption {
        type = lib.types.str;
        default = "/mnt/storage/shows";
        description = "Destination show library path.";
      };

      kinderMovies = lib.mkOption {
        type = lib.types.str;
        default = "/mnt/storage/kinder/filme";
        description = "Destination kids movie library path (kinder sub-lane).";
      };

      kinderShows = lib.mkOption {
        type = lib.types.str;
        default = "/mnt/storage/kinder/serien";
        description = "Destination kids show library path (kinder sub-lane).";
      };
    };

    formats = {
      movie = lib.mkOption {
        type = lib.types.str;
        default = "{name} ({year})/{name} ({year}).{extension}";
        description = "Movie destination path and filename format.";
      };

      episode = lib.mkOption {
        type = lib.types.str;
        default = "{series}/Season {season:02}/{series} - S{season:02}E{episode:02} - {title}.{extension}";
        description = "Episode destination path and filename format.";
      };
    };

    ignore = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        ".*sample.*"
        # mnamer re.searches these against the FULL absolute path
        # (re.IGNORECASE). The former "^RARBG.*" could never match (paths
        # start with "/"); segment-anchor instead of plain substring so
        # scene releases merely SUFFIXED with -RARBG still import —
        # only RARBG-prefixed junk (RARBG.txt & co) is skipped.
        "(^|/)RARBG.*"
        ".*\\.part[0-9]+.*"
        ".*\\btrailer\\b.*"
      ];
      description = "Regex patterns to ignore (matched against full paths).";
    };

    extraIgnore = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional ignore regexes appended to `ignore` in the generated config.";
    };

    mask = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "mkv"
        "mp4"
        "m4v"
        "avi"
        "ts"
        "wmv"
        "srt"
        "ass"
        "ssa"
        "sub"
        "idx"
      ];
      description = "Allowed file extensions for processing.";
    };

    replaceBefore = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Replacement mapping applied before formatting.";
    };

    replaceAfter = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        # "&" = "and" removed 2026-11-17: canonical titles keep the "&"
        # (mnamer language=de writes the TMDB title verbatim, and silo's
        # matcher doesn't normalize and→& — scene-style "and" names were
        # exactly the batch that failed auto-matching). "&" is
        # filesystem/NFS-safe.
        "@" = "at";
        ";" = ",";
      };
      description = "Replacement mapping applied after formatting.";
    };

    # No apiKeys.* options on purpose: any key value would be serialized
    # into settingsFile — a world-readable /nix/store path — violating the
    # repo's sops-only secrets rule. If keys are ever needed, render the
    # config from a sops secret instead (see features.litellm configFile).
    extraSettings = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Extra raw mnamer JSON settings merged into the generated config.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = resolvedPackage != null;
        message = "features.mnamer.enable is true, but no mnamer package was found. Set features.mnamer.package explicitly.";
      }
      {
        assertion = downloads != movies && downloads != shows;
        message = "features.mnamer: downloads path must be separate from movies/shows destinations.";
      }
      {
        assertion = movies != shows;
        message = "features.mnamer: movie and show destination paths must differ.";
      }
      {
        assertion = downloads != kinderMovies && downloads != kinderShows && kinderMovies != kinderShows;
        message = "features.mnamer: downloads and the kinder destinations must all differ.";
      }
    ];

    # mkIf gate: without it a null resolvedPackage crashes eval on list
    # coercion before the friendly assertion above can fire.
    environment.systemPackages = lib.mkIf (resolvedPackage != null) [
      resolvedPackage
      mnamerTools
    ];
  };
}
