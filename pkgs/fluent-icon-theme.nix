{ fluent-icon-theme, fetchFromGitHub }:
fluent-icon-theme.overrideAttrs {
  version = "2026-07-27-unstable-2026-08-30";
  src = fetchFromGitHub {
    owner = "vinceliuice";
    repo = "Fluent-icon-theme";
    rev = "c8a244f571ef8fb47812bdc9dbce76546cedce69";
    hash = "sha256-rodsZX3SK1CUVlpaXNv4uPDSZkFYgce4OUVAjxULt4E=";
  };
  postInstall = ''
    find $out/share/icons -xtype l -delete
  '';
}
