{
  lib,
  appimageTools,
  fetchurl,
}:

let
  pname = "zcode";
  version = "4.2.4";

  src = fetchurl {
    url = "https://cdn-zcode.z.ai/zcode/electron/releases/${version}/linux-x64/ZCode-${version}-linux-x64.AppImage";
    hash = "sha256-eMHb2VkUct+SVurIaFzZeFZ+ztvx+LShqBEDfxijD+U=";
  };

  appimageContents = appimageTools.extract {
    inherit pname version src;
  };
in
appimageTools.wrapType2 {
  inherit pname version src;

  extraInstallCommands = ''
    install -m 444 -D ${appimageContents}/zcode.desktop -t $out/share/applications
    substituteInPlace $out/share/applications/zcode.desktop \
      --replace-fail 'Exec=AppRun' 'Exec=${pname}'
    cp -r ${appimageContents}/usr/share/icons $out/share
  '';

  meta = {
    description = "Agentic coding desktop app from Z.ai";
    homepage = "https://zcode.z.ai/en";
    license = lib.licenses.unfree;
    mainProgram = "zcode";
    platforms = [ "x86_64-linux" ];
    maintainers = [ ];
  };
}
