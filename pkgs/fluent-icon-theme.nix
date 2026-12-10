{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
  gtk3,
  hicolor-icon-theme,
  roundedIcons ? false,
  blackPanelIcons ? false,
  allColorVariants ? false,
  colorVariants ? [ ],
}:
let
  pname = "Fluent-icon-theme";
in
lib.checkListOfEnum "${pname}: available color variants"
  [
    "standard"
    "green"
    "grey"
    "orange"
    "pink"
    "purple"
    "red"
    "yellow"
    "teal"
  ]
  colorVariants

  stdenvNoCC.mkDerivation
  {
    inherit pname;
    version = "unstable-2026-08-30";

    src = fetchFromGitHub {
      owner = "vinceliuice";
      repo = "Fluent-icon-theme";
      rev = "c8a244f";
      hash = "sha256-rodsZX3SK1CUVlpaXNv4uPDSZkFYgce4OUVAjxULt4E=";
    };

    nativeBuildInputs = [
      gtk3
    ];

    buildInputs = [ hicolor-icon-theme ];

    dontPatchELF = true;
    dontRewriteSymlinks = true;
    dontDropIconThemeCache = true;

    postPatch = ''
      patchShebangs install.sh
    '';

    installPhase = ''
      runHook preInstall

      ./install.sh --dest $out/share/icons \
        --name Fluent \
        ${toString colorVariants} \
        ${lib.optionalString allColorVariants "--all"} \
        ${lib.optionalString roundedIcons "--round"} \
        ${lib.optionalString blackPanelIcons "--black"}

      # Remove broken symlinks from upstream (icons linked to non-existent search.svg, etc.)
      # -xtype l = broken links, matched in-process (no fork per symlink)
      find $out/share/icons -xtype l -delete

      runHook postInstall
    '';

    meta = {
      description = "Fluent icon theme for linux desktops (git main)";
      homepage = "https://github.com/vinceliuice/Fluent-icon-theme";
      license = lib.licenses.gpl3Plus;
      platforms = lib.platforms.linux;
      maintainers = with lib.maintainers; [ icy-thought ];
    };
  }
