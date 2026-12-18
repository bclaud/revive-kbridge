{
  description = "Revive KBridge - Multi-printer Anycubic Kobra Moonraker bridge in Elixir/Phoenix";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      forEachSystem =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          f (
            import nixpkgs {
              inherit system;
            }
          )
        );
    in
    {
      packages = forEachSystem (
        pkgs:
        let
          pname = "revive-kbridge";
          version = "0.1.0";
          src = self;

          mixFodDeps = pkgs.beamPackages.fetchMixDeps {
            pname = "${pname}-deps";
            inherit version src;
            hash = "sha256-zOM+qozJlVBaOpK9REdGaoYrE2TPyieI2dBUZ8Deorc=";
          };

          revive-kbridge = pkgs.beamPackages.mixRelease {
            inherit
              pname
              version
              src
              mixFodDeps
              ;
            mixReleaseName = "revive_kbridge";
            removeCookie = true;

            postBuild = ''
              mkdir -p priv/static/assets
              ${pkgs.tailwindcss_4}/bin/tailwindcss \
                --input=assets/css/app.css \
                --output=priv/static/assets/app.css \
                --minify
              NODE_PATH="$PWD/deps" ${pkgs.esbuild}/bin/esbuild \
                assets/js/app.js \
                --bundle --target=es2022 --minify \
                --outdir=priv/static/assets \
                --external:/fonts/* --external:/images/*
              mix phx.digest --no-deps-check
            '';

            meta = with pkgs.lib; {
              description = "Multi-printer Anycubic Kobra (Firmware 2.0) Moonraker bridge in Elixir & Phoenix LiveView";
              license = licenses.mit;
              platforms = platforms.linux;
              mainProgram = "revive_kbridge";
            };
          };
        in
        {
          inherit revive-kbridge;
          default = revive-kbridge;
        }
      );

      nixosModules = {
        revive-kbridge = import ./nix/module.nix self;
        default = self.nixosModules.revive-kbridge;
      };

      devShells = forEachSystem (pkgs: {
        default = pkgs.mkShell {
          name = "revive-kbridge-shell";

          buildInputs = with pkgs; [
            beamPackages.elixir
            beamPackages.erlang
            ffmpeg
            sqlite
            inotify-tools
            esbuild
            tailwindcss_4
            git
          ];

          LOCALE_ARCHIVE =
            if pkgs.stdenv.hostPlatform.isLinux then "${pkgs.glibcLocalesUtf8}/lib/locale/locale-archive" else "";

          MIX_ESBUILD_PATH = "${pkgs.esbuild}/bin/esbuild";
          MIX_TAILWIND_PATH = "${pkgs.tailwindcss_4}/bin/tailwindcss";

          shellHook = ''
            mkdir -p "$PWD/.nix-shell/.mix" "$PWD/.nix-shell/.hex"
            export MIX_HOME="$PWD/.nix-shell/.mix"
            export HEX_HOME="$PWD/.nix-shell/.hex"
            export MIX_ARCHIVES="$MIX_HOME/archives"
            export ERL_AFLAGS="-kernel shell_history enabled"
          '';
        };
      });

      formatter = forEachSystem (pkgs: pkgs.nixfmt);
    };
}
