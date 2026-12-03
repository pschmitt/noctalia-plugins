{
  lib,
  stdenvNoCC,
  hyprland,
  mickey ? null,
}:

stdenvNoCC.mkDerivation {
  pname = "noctalia-mickey";
  inherit (lib.importTOML ../../plugins/mickey/plugin.toml) version;
  src = ../../plugins/mickey;
  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    dest=$out/share/noctalia-plugins/mickey
    mkdir -p "$dest"
    cp plugin.toml cursor.luau mickey.png README.md "$dest"/
    cp -r translations "$dest"/
    substitute service.luau "$dest"/service.luau \
      --replace-fail '@mickey@' '${if mickey == null then "mickey" else lib.getExe mickey}' \
      --replace-fail '@hyprctl@' '${lib.getExe' hyprland "hyprctl"}'
    substitute lockscreen.luau "$dest"/lockscreen.luau \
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
