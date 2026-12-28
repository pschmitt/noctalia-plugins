{
  description = "Noctalia plugins maintained by pschmitt";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    noctalia.url = "github:noctalia-dev/noctalia";
    noctalia.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      noctalia,
      ...
    }:
    let
      systems = [
        "aarch64-linux"
        "x86_64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      # Linux package builds and checks run on Circus.
      hydraJobs = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (system: {
        packages = self.packages.${system} or { };
        checks = self.checks.${system} or { };
      });

      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          noctalia-battery-icon = pkgs.callPackage ./pkgs/noctalia-battery-icon { };
          noctalia-duo-status = pkgs.callPackage ./pkgs/noctalia-duo-status { };
          noctalia-fan-control = pkgs.callPackage ./pkgs/noctalia-fan-control { };
          noctalia-feierabend = pkgs.callPackage ./pkgs/noctalia-feierabend { };
          noctalia-ha-ai-usage = pkgs.callPackage ./pkgs/noctalia-ha-ai-usage { };
          noctalia-ha = pkgs.callPackage ./pkgs/noctalia-ha { };
          noctalia-lan-mouse = pkgs.callPackage ./pkgs/noctalia-lan-mouse { };
          noctalia-mic-state = pkgs.callPackage ./pkgs/noctalia-mic-state { };
          noctalia-mickey = pkgs.callPackage ./pkgs/noctalia-mickey { mickey = null; };
          noctalia-obs-studio = pkgs.callPackage ./pkgs/noctalia-obs-studio { };
          noctalia-screencast = pkgs.callPackage ./pkgs/noctalia-screencast { };
          noctalia-syncthing = pkgs.callPackage ./pkgs/noctalia-syncthing { };
          noctalia-touch-keyboard = pkgs.callPackage ./pkgs/noctalia-touch-keyboard { };
          noctalia-timewarrior = pkgs.callPackage ./pkgs/noctalia-timewarrior { };
          default = pkgs.symlinkJoin {
            name = "noctalia-plugins";
            paths = [
              (pkgs.callPackage ./pkgs/noctalia-battery-icon { })
              (pkgs.callPackage ./pkgs/noctalia-duo-status { })
              (pkgs.callPackage ./pkgs/noctalia-fan-control { })
              (pkgs.callPackage ./pkgs/noctalia-feierabend { })
              (pkgs.callPackage ./pkgs/noctalia-ha-ai-usage { })
              (pkgs.callPackage ./pkgs/noctalia-ha { })
              (pkgs.callPackage ./pkgs/noctalia-lan-mouse { })
              (pkgs.callPackage ./pkgs/noctalia-mic-state { })
              (pkgs.callPackage ./pkgs/noctalia-mickey { mickey = null; })
              (pkgs.callPackage ./pkgs/noctalia-obs-studio { })
              (pkgs.callPackage ./pkgs/noctalia-screencast { })
              (pkgs.callPackage ./pkgs/noctalia-syncthing { })
              (pkgs.callPackage ./pkgs/noctalia-touch-keyboard { })
              (pkgs.callPackage ./pkgs/noctalia-timewarrior { })
            ];
          };
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          plugins =
            pkgs.runCommand "noctalia-plugins-check"
              {
                nativeBuildInputs = [
                  noctalia.packages.${system}.default
                  pkgs.imagemagick
                  pkgs.jq
                  pkgs.taplo
                ];
                buildInputs = [ self.packages.${system}.default ];
                src = ./.;
              }
              ''
                cd "$src"
                for plugin in plugins/*; do
                  test -f "$plugin/plugin.toml" || continue
                  noctalia plugins lint "$plugin"
                  taplo check "$plugin/plugin.toml"
                  for translation in "$plugin"/translations/*.json; do
                    test -f "$translation" || continue
                    jq -e . "$translation" >/dev/null
                  done
                done
                for image in assets/*.png plugins/*/screenshots/*.png plugins/*/assets/*.png; do
                  test -f "$image" || continue
                  magick identify "$image" >/dev/null
                done
                touch "$out"
              '';
        }
      );

      apps = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          fontsConf = pkgs.makeFontsConf {
            fontDirectories = [
              pkgs.jetbrains-mono
              pkgs.dejavu_fonts
            ];
          };
          screenshots = pkgs.writeShellApplication {
            name = "noctalia-plugins-screenshots";
            runtimeInputs = [
              noctalia.packages.${system}.default
              pkgs.dbus
              pkgs.ffmpeg-headless
              pkgs.findutils
              pkgs.fontconfig
              pkgs.gnused
              pkgs.grim
              pkgs.imagemagick
              pkgs.librsvg
              pkgs.python3
              pkgs.socat
              pkgs.sway
            ];
            text = ''
              export FONTCONFIG_FILE="${fontsConf}"
              export TZDIR="${pkgs.tzdata}/share/zoneinfo"
              export LIBGL_DRIVERS_PATH="${pkgs.mesa}/lib/dri"
              export __EGL_VENDOR_LIBRARY_FILENAMES="${pkgs.mesa}/share/glvnd/egl_vendor.d/50_mesa.json"
              export GALLIUM_DRIVER="llvmpipe"
              exec bash ./scripts/take-screenshots.sh "$@"
            '';
          };
          liveTest = pkgs.writeShellApplication {
            name = "noctalia-plugins-live-test";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.findutils
              pkgs.gawk
              pkgs.getconf
              pkgs.gnugrep
              pkgs.gnused
              pkgs.grim
              pkgs.python3
              pkgs.sway
            ];
            text = ''
              export NOCTALIA_PLUGINS_DIR="${self.packages.${system}.default}/share/noctalia-plugins"
              exec bash ${./scripts/live-test.sh} "$@"
            '';
          };
        in
        {
          screenshots = {
            type = "app";
            program = "${screenshots}/bin/noctalia-plugins-screenshots";
          };
          live-test = {
            type = "app";
            program = "${liveTest}/bin/noctalia-plugins-live-test";
          };
        }
      );

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}
