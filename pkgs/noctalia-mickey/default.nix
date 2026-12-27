{
  lib,
  stdenvNoCC,
  hyprland,
  socat,
  mickey ? null,
}:

stdenvNoCC.mkDerivation {
  pname = "noctalia-mickey";
  inherit (lib.importTOML ../../plugins/mickey/plugin.toml) version;

  src = lib.fileset.toSource {
    root = ../../plugins/mickey;
    fileset = lib.fileset.unions [
      ../../plugins/mickey/plugin.toml
      ../../plugins/mickey/service.luau
      ../../plugins/mickey/cursor.luau
      ../../plugins/mickey/lockscreen.luau
      ../../plugins/mickey/mickey.png
      ../../plugins/mickey/README.md
      ../../plugins/mickey/translations
    ];
  };

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    dest=$out/share/noctalia-plugins/mickey
    mkdir -p "$dest"
    cp plugin.toml cursor.luau lockscreen.luau mickey.png README.md "$dest"/
    cp -r translations "$dest"/
    substitute service.luau "$dest"/service.luau \
      --replace-fail '@socat@' '${lib.getExe socat}' \
      --replace-fail '@hyprctl@' '${lib.getExe' hyprland "hyprctl"}' \
      --replace-fail '@mickey@' '${if mickey == null then "mickey" else lib.getExe mickey}'
    runHook postInstall
  '';

  meta = {
    description = "Mickey lockscreen input and cursor indicators for Noctalia";
    license = lib.licenses.gpl3Only;
    maintainers = [ lib.maintainers.pschmitt ];
    platforms = lib.platforms.linux;
  };
}
