{
  lib,
  inputs,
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
            postgrestPackage = inputs.postgrest.packages.${pkgs.stdenv.hostPlatform.system}.default;
          };
        }
      ];

      env = {
        NU_LIB_DIRS = "${config.devenv.root}/scripts";
      };

      # Lint tasks run directly before enterTest. Git hooks remain active for commits.
      tasks."devenv:git-hooks:run".exec = lib.mkForce null;

      stdenv = lib.mkDefault pkgs.stdenvNoCC;

      cachix.pull = [
        "data-proxy"
        "postgrest"
      ];

      packages = with pkgs; [
        nushell
        sqlite
      ];
    };
}
