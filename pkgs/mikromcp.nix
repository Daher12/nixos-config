{
  lib,
  buildNpmPackage,
  fetchurl,
}:

let
  version = "1.20.0";
in
buildNpmPackage {
  pname = "mikromcp";
  inherit version;

  src = fetchurl {
    url = "https://registry.npmjs.org/mikromcp/-/mikromcp-${version}.tgz";
    hash = "sha256-n3swEJP45b2o8F0ftGmGL/LRabnLIv1tnwzCcOzJrEo=";
  };

  # The npm registry tarball ships no package-lock.json (npm pack drops
  # it), but the npmDepsHash fingerprinting needs one — vendored from the
  # package's repo at the released commit. buildNpmPackage forwards
  # postPatch into fetchNpmDeps, so this one copy feeds both the deps FOD
  # and the build tree (no intermediate src derivation).
  postPatch = ''
    cp ${./mikromcp-package-lock.json} package-lock.json
  '';

  npmDepsHash = "sha256-Jk8buqk4WSOOI2vqVwUvEMqBu9xpoIAoCALa46yIsy8=";

  # dist/main.js is a prebuilt bundle and only production deps are runtime
  # imports — keep the dev toolchain (typescript/vitest/esbuild) out of the
  # build tree's npm ci as well ($out never sees it: npmInstallHook prunes).
  npmFlags = [ "--omit=dev" ];

  dontNpmBuild = true;

  meta = {
    description = "Production-grade MCP server for MikroTik RouterOS";
    homepage = "https://github.com/AliKarami/MikroMCP";
    license = lib.licenses.mit;
    mainProgram = "mikromcp";
    platforms = lib.platforms.linux;
  };
}
