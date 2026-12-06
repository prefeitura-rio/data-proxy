{
  lib,
  pkgs,
  ...
}:
{
  imports = [
    ./profiles/default.nix
    ./profiles/ci.nix
    ./profiles/python.nix
    ./profiles/lua.nix
    ./profiles/backend.nix
    ./profiles/tools.nix
  ];

  profiles.base.module =
    {
      config,
      ...
    }:
    {
      imports = [
        {
          key = "data-proxy-utils";
          config._module.args = {
            data = import ./data.nix { inherit config; };
            utils = import ./lib.nix { inherit lib config; };
          };
        }
      ];

      env = {
        NU_LIB_DIRS = "${config.devenv.root}/scripts";
      };

      stdenv = lib.mkDefault pkgs.stdenvNoCC;

      cachix.pull = [ "data-proxy" ];

      packages = with pkgs; [
        nushell
        sqlite
      ];
    };
}
