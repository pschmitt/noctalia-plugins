{ lib, stdenvNoCC }:

stdenvNoCC.mkDerivation {
  pname = "noctalia-feierabend";
  inherit (lib.importTOML ../../plugins/feierabend/plugin.toml) version;

  src = lib.fileset.toSource {
    root = ../../plugins/feierabend;
    fileset = lib.fileset.unions [
      ../../plugins/feierabend/plugin.toml
      ../../plugins/feierabend/service.luau
      ../../plugins/feierabend/widget.luau
      ../../plugins/feierabend/bar.luau
      ../../plugins/feierabend/README.md
      ../../plugins/feierabend/translations
    ];
  };

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall

    dest=$out/share/noctalia-plugins/feierabend
    mkdir -p "$dest"

    cp plugin.toml service.luau widget.luau bar.luau README.md "$dest"/
    cp -r translations "$dest"/

    runHook postInstall
  '';

  meta = {
    description = "Lockscreen and bar countdown indicator for zhj feierabend's shutdown timer";
    license = lib.licenses.mit;
    maintainers = with lib.maintainers; [ pschmitt ];
    platforms = lib.platforms.linux;
  };
}
