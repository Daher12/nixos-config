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

  json = pkgs.formats.json { };

  # One generator, two configs (one per lane). The main config excludes
  # the kinder subtree (mnamer matches ignore regexes against the full
  # absolute path), so a main-lane import never pulls kids titles into
  # movies/shows. The kinder config must not carry the exclusion.
  mkSettings =
    {
      movieDirectory,
      episodeDirectory,
      episodeApi,
      laneIgnore,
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

        ignore = ignore ++ cfg.extraIgnore ++ laneIgnore;

        no_overwrite = cfg.noOverwrite;
        no_guess = cfg.noGuess;

        episode_api = episodeApi;

        movie_directory = movieDirectory;
        episode_directory = episodeDirectory;

        movie_format = movie;
        episode_format = episode;

        replace_before = replaceBefore;
        replace_after = replaceAfter;
      }
      // extraSettings
    );

  settingsFile = mkSettings {
    movieDirectory = movies;
    episodeDirectory = shows;
    inherit (cfg) episodeApi;
    laneIgnore = [ ".*/kinder/.*" ];
  };

  kinderSettingsFile = mkSettings {
    movieDirectory = kinderMovies;
    episodeDirectory = kinderShows;
    episodeApi = cfg.kinderEpisodeApi;
    laneIgnore = [ ];
  };

  pythonLib = pkgs.mnamer-python-lib;

  mnamerTools = pkgs.writeShellApplication {
    name = "mnamer-tools";
    runtimeInputs = [
      cfg.package
      pkgs.coreutils
      pkgs.python3
    ];
    text = ''
            export PYTHONPATH="${pythonLib}''${PYTHONPATH:+:$PYTHONPATH}"

            common=(
              --mnamer ${lib.getExe cfg.package}
              --episode-format ${lib.escapeShellArg episode}
              --replace-after ${lib.escapeShellArg (builtins.toJSON replaceAfter)}
            )

            case "''${1-}" in
              overview)
                shift
                exec python3 "${pythonLib}/mnamer_tools.py" "''${common[@]}" \
                  --lane-dir ${lib.escapeShellArg downloads} \
                  --config ${lib.escapeShellArg settingsFile} \
                  --shows-dir ${lib.escapeShellArg shows} \
                  "$@"
                ;;

              kinder-overview)
                shift
                exec python3 "${pythonLib}/mnamer_tools.py" "''${common[@]}" \
                  --lane-dir ${lib.escapeShellArg "${downloads}/kinder"} \
                  --config ${lib.escapeShellArg kinderSettingsFile} \
                  --shows-dir ${lib.escapeShellArg kinderShows} \
                  "$@"
                ;;

              *)
                cat <<'EOF'
      Usage:
        mnamer-tools overview         # main lane: overview + confirm + 3-suggestion picker
        mnamer-tools kinder-overview  # kinder sub-lane

        --no-prompt   print overview table only; move nothing
        --ascii       pure-ASCII glyphs
      Exit: 0 ran or nothing to do · 3 declined · 1 failure · 130 interrupted
      EOF
                exit 1
                ;;
            esac
    '';
  };

  # Independent episode renamer/mover: no mnamer in its closure.
  doer = pkgs.writeShellApplication {
    name = "doer";
    runtimeInputs = [
      pkgs.python3
    ];
    text = ''
      export PYTHONPATH="${pythonLib}''${PYTHONPATH:+:$PYTHONPATH}"
      export DOER_SHOWS_DIR=${lib.escapeShellArg shows}
      export DOER_KINDER_SHOWS_DIR=${lib.escapeShellArg kinderShows}
      export DOER_KINDER_LANE=${lib.escapeShellArg "${downloads}/kinder"}
      export DOER_EPISODE_FORMAT=${lib.escapeShellArg episode}
      export DOER_REPLACE_AFTER=${lib.escapeShellArg (builtins.toJSON replaceAfter)}
      export DOER_IGNORE=${lib.escapeShellArg (builtins.toJSON (ignore ++ cfg.extraIgnore))}
      exec python3 "${pythonLib}/media_doer.py" "$@"
    '';
  };
in
{
  options.features.mnamer = {
    enable = lib.mkEnableOption "mnamer media organization tooling";

    package = lib.mkPackageOption pkgs "mnamer" { };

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
    # instead; leftovers go through the mnamer-tools picker or doer.
    noGuess = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Skip files without metadata hits instead of renaming them from parsed filenames.";
    };

    # Episode provider: TvMaze (mnamer's default) sends no language
    # parameter and is not localized — its catalog is English-primary, so
    # German-named kids releases ("Feuerwehrmann.Sam…") find zero hits…
    # except via TvMaze's alias search, which catches some titles
    # ("Bob der Baumeister" → "Bob the Builder"). TVDb WAS the German
    # option (language=de search) but its v3 /search/series went 404
    # (~2026-11, probed live; v4 rejects mnamer's bundled key) — TvDb
    # search is dead in mnamer 2.7.2, so both lanes ride TvMaze for
    # auto-match and the German series residue flows through the
    # mnamer-tools picker or standalone doer. Keep the option single-valued
    # until a live provider replaces TvDb.
    episodeApi = lib.mkOption {
      type = lib.types.enum [ "tvmaze" ];
      default = "tvmaze";
      description = "Episode metadata provider for the main lane (config key episode_api).";
    };

    kinderEpisodeApi = lib.mkOption {
      type = lib.types.enum [ "tvmaze" ];
      default = "tvmaze";
      description = "Episode metadata provider for the kinder lane — TvMaze (alias search, alive); TvDb search is dead upstream, German residue goes through the mnamer-tools picker.";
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
        # mnamer re.searches these against the FULL absolute path
        # (re.IGNORECASE). End-anchor sample/trailer to the filename so
        # "The.Sampler", "Trailer.Park.Boys" and "...Hallows.Part2" stay
        # importable; only "<name>.sample.<ext>" / "<name>.trailer.<ext>"
        # extras are skipped.
        "(?:^|[/._ -])sample\\.[^./]+$"
        # Sample folders and "sample-…" extras (the pattern above only
        # catches "<name>.sample.<ext>").
        "(?:^|/)samples?/"
        "(?:^|/)sample-"
        # The former "^RARBG.*" could never match (paths start with "/");
        # segment-anchor instead of plain substring so scene releases
        # merely SUFFIXED with -RARBG still import — only RARBG-prefixed
        # junk (RARBG.txt & co) is skipped.
        "(^|/)RARBG.*"
        # Case-sensitive on purpose: ".part1.mkv" is an incomplete-download
        # fragment, while "...Part2.mkv" is a real title.
        "(?-i:\\.part[0-9]+)\\.[^./]+$"
        "(?:^|[/._ -])trailer\\.[^./]+$"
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
        # "&" = "and" removed 2026-11-17 (silo's matcher didn't normalize
        # and→&). Note mnamer 2.7.2's str_sanitize strips "&" outright
        # regardless, so library names contain neither "&" nor "and";
        # doer mirrors that sanitizer. "@"/";" are replaced before the
        # sanitize pass, so they survive as "at"/",".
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
        assertion = cfg.noGuess;
        message = "features.mnamer.noGuess must be true — unattended guessing renames unmatched files into the libraries.";
      }
      {
        assertion =
          !(
            builtins.intersectAttrs {
              no_guess = null;
              no_overwrite = null;
              batch = null;
              ignore = null;
              mask = null;
              api_key_omdb = null;
              api_key_tmdb = null;
              api_key_tvdb = null;
              api_key_tvmaze = null;
            } cfg.extraSettings != { }
          );
        message = "features.mnamer.extraSettings must not override no_guess/no_overwrite/batch/ignore/mask or carry api_key_* values — use the module options; keys belong in sops, never in the store-readable config.";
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
      {
        assertion = !lib.hasInfix "kinder" downloads;
        message = "features.mnamer: paths.downloads must not contain a 'kinder' segment — the main config excludes /kinder/ paths, so a lane under one would scan nothing.";
      }
      {
        assertion =
          !lib.hasPrefix "${downloads}/" movies
          && !lib.hasPrefix "${downloads}/" shows
          && !lib.hasPrefix "${downloads}/" kinderMovies
          && !lib.hasPrefix "${downloads}/" kinderShows;
        message = "features.mnamer: destinations must not live inside the downloads lane — the import would move files into their own source tree.";
      }
    ];

    environment.systemPackages = [
      cfg.package
      mnamerTools
      doer
    ];
  };
}
