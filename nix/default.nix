{
  lib,
  inputs,
  pkgs,
  ...
}:
{
  imports = [
    ./profiles/ci.nix
    ./profiles/default.nix
    ./profiles/tools.nix
  ];

  profiles.base.module =
    {
      config,
      ...
    }:
    let
      utils = import ./lib { inherit lib pkgs config; };
    in
    {
      key = "data-proxy-base";

      options.images = lib.mkOption {
        type = lib.types.attrsOf lib.types.package;
        default = { };
        description = "The OCI images by name. The command devenv build outputs.images.<name> builds one.";
      };

      config = {
        _module.args = {
          data = import ./data.nix { inherit config; };
          inherit utils;
          plugin = pkgs.callPackage ../plugin/package.nix { inherit inputs utils; };
          postgrestPackage = pkgs.runCommand "postgrest-16.7" { meta.mainProgram = "postgrest"; } ''
            install -Dm755 ${inputs.postgrest}/postgrest $out/bin/postgrest
          '';
        };

        outputs.images = config.images;

        env.NU_LIB_DIRS = "${config.devenv.root}/scripts";

        tasks."devenv:git-hooks:run".exec = lib.mkForce null;

        stdenv = lib.mkDefault pkgs.stdenvNoCC;

        cachix = {
          pull = [ "data-proxy" ];
          push = "data-proxy";
        };

        packages = with pkgs; [
          nushell
          sqlite
        ];
      };
    };
}
