{
  lib,
  stdenvNoCC,
  writeShellApplication,
  glib,
  procps,
  util-linux,
  systemd,
  squeekboard,
  coreutils,
}:
let
  controller = writeShellApplication {
    name = "touch-keyboard";
    runtimeInputs = [
      glib
      procps
      util-linux
      systemd
      squeekboard
      coreutils
    ];
    text = builtins.readFile ../../plugins/touch-keyboard/keyboard.sh;
  };
in
stdenvNoCC.mkDerivation {
  pname = "noctalia-touch-keyboard";
  inherit (lib.importTOML ../../plugins/touch-keyboard/plugin.toml) version;

  src = lib.fileset.toSource {
    root = ../../plugins/touch-keyboard;
    fileset = lib.fileset.unions [
      ../../plugins/touch-keyboard/plugin.toml
      ../../plugins/touch-keyboard/service.luau
      ../../plugins/touch-keyboard/bar.luau
      ../../plugins/touch-keyboard/README.md
      ../../plugins/touch-keyboard/translations
    ];
  };

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    dest=$out/share/noctalia-plugins/touch-keyboard
    mkdir -p "$dest" "$out/bin"
    cp plugin.toml service.luau bar.luau README.md "$dest"/
    cp -r translations "$dest"/
    substituteInPlace "$dest"/service.luau \
      --replace-fail '"touch-keyboard", action' '"${controller}/bin/touch-keyboard", action'
    ln -s ${controller}/bin/touch-keyboard "$out/bin/touch-keyboard"
    runHook postInstall
  '';

  meta = {
    description = "Noctalia touch keyboard toggle";
    license = lib.licenses.gpl3Only;
    maintainers = [ lib.maintainers.pschmitt ];
    platforms = lib.platforms.linux;
  };
}
