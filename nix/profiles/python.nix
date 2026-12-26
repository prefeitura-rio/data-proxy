{ ... }:
{
  profiles.python = {
    extends = [ "base" ];
    module =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      {
        env = {
          UV_LINK_MODE = "hardlink";
          UV_PROJECT_ENVIRONMENT = lib.mkForce "${config.devenv.root}/sync/.venv";
        };

        languages.python = {
          enable = true;
          package = pkgs.python314;
          lsp.enable = lib.mkDefault false;
          uv = {
            enable = true;
            package =
              with pkgs;
              symlinkJoin {
                name = "uv";
                paths = [ uv ];
                nativeBuildInputs = [ makeWrapper ];
                postBuild = "wrapProgram $out/bin/uv --prefix LD_LIBRARY_PATH : ${
                  lib.makeLibraryPath [ stdenv.cc.cc ]
                }";
              };
          };
        };
      };
  };
}
