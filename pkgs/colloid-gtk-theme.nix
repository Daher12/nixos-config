{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
  jdupes,
  sassc,
  themeVariants ? [ ],
  colorVariants ? [ ],
  sizeVariants ? [ ],
  tweaks ? [ ],
}:

let
  pname = "colloid-gtk-theme";

in
lib.checkListOfEnum "colloid-gtk-theme: theme variants"
  [
    "default"
    "purple"
    "pink"
    "red"
    "orange"
    "yellow"
    "green"
    "teal"
    "grey"
    "all"
  ]
  themeVariants
  lib.checkListOfEnum
  "colloid-gtk-theme: color variants"
  [ "standard" "light" "dark" ]
  colorVariants
  lib.checkListOfEnum
  "colloid-gtk-theme: size variants"
  [ "standard" "compact" ]
  sizeVariants
  lib.checkListOfEnum
  "colloid-gtk-theme: tweaks"
  [
    "nord"
    "dracula"
    "gruvbox"
    "everforest"
    "catppuccin"
    "all"
    "black"
    "rimless"
    "normal"
    "float"
  ]
  tweaks

  stdenvNoCC.mkDerivation
  {
    inherit pname;
    version = "unstable-2026-08-22";

    src = fetchFromGitHub {
      owner = "vinceliuice";
      repo = "colloid-gtk-theme";
      rev = "fe11342";
      hash = "sha256-Q6KPtWHN06KWBOwgxufRTGahh/Ij4ofvE1uODm0lytU=";
    };

    nativeBuildInputs = [
      jdupes
      sassc
    ];

    # No propagated gtk-engine-murrine: nixpkgs 26.11 removed it (GTK2
    # dependency). Our runtime is GTK3/GTK4 only.
    postPatch = ''
      patchShebangs install.sh
    '';

    installPhase = ''
      runHook preInstall

      # No --libadwaita: upstream's flag installs gtk-4.0 into $HOME/.config,
      # which the sandbox HOME="$TMPDIR" discards. The --dest install still
      # compiles gtk-4.0/{gtk,gtk-dark}.css into each theme dir — the piece
      # home/theme.nix's runtime symlink farm consumes.
      name= HOME="$TMPDIR" ./install.sh \
        ${lib.optionalString (themeVariants != [ ]) "--theme " + toString themeVariants} \
        ${lib.optionalString (colorVariants != [ ]) "--color " + toString colorVariants} \
        ${lib.optionalString (sizeVariants != [ ]) "--size " + toString sizeVariants} \
        ${lib.optionalString (tweaks != [ ]) "--tweaks " + toString tweaks} \
        --dest $out/share/themes

      jdupes --quiet --link-soft --recurse $out/share

      runHook postInstall
    '';

    meta = {
      description = "Modern and clean Gtk theme (git main for GNOME 50 support)";
      homepage = "https://github.com/vinceliuice/Colloid-gtk-theme";
      license = lib.licenses.gpl3Only;
      platforms = lib.platforms.unix;
      maintainers = [ lib.maintainers.romildo ];
    };
  }
