{ ... }:
{
  profiles.plugin = {
    extends = [ "lua" ];
    module =
      {
        config,
        inputs,
        lib,
        pkgs,
        utils,
        ...
      }:
      let
        stablePkgs = inputs.nixpkgs-stable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
        plugin = stablePkgs.callPackage ./package.nix { };
        xmakeTypes = pkgs.symlinkJoin {
          name = "xmake-luals-types";
          paths = [
            "${inputs.xmake-types}/library"
            (pkgs.writeTextDir "xmake-compat.d.lua" (builtins.readFile ../nix/lua/xmake.d.lua))
          ];
        };
      in
      {
        key = "data-proxy-plugin";
        outputs.plugin = plugin;
        inputsFrom = [ plugin ];
        stdenv = lib.mkOverride 800 plugin.stdenv;

        env = {
          XMAKE_GLOBALDIR = "${config.devenv.root}/plugin/.xmake/global";
          XMAKE_TYPES = "${xmakeTypes}";
        };

        git-hooks.hooks = {
          plugin-lua-lint = utils.mkHook {
            profile = "plugin";
            task = "plugin:lint:lua";
            files = "^plugin/modules/.*\\.lua$|^plugin/(selene\\.toml|xmake\\.yaml)$|^nix/profiles/lua\\.nix$";
          };
          plugin-lua-format = utils.mkHook {
            profile = "plugin";
            task = "plugin:lint:fmt";
            files = "^plugin/modules/.*\\.lua$|^plugin/\\.stylua(\\.toml|ignore)$|^nix/profiles/lua\\.nix$";
          };
          plugin-lua-types = utils.mkHook {
            profile = "plugin";
            task = "plugin:lint:types";
            files = "^plugin/modules/.*\\.lua$|^plugin/(devenv\\.nix|\\.luarc\\.json)$|^nix/(lua/xmake\\.d\\.lua|profiles/lua\\.nix)$|^devenv\\.(yaml|lock)$";
          };
        };

        tasks = {
          "devenv:git-hooks:run".exec = lib.mkForce null;
        }
        // lib.mapAttrs (_: task: task // { cwd = "${config.devenv.root}/plugin"; }) {
          "plugin:format:lua" = {
            description = "Format Lua implementation modules, excluding xmake.lua.";
            exec = "exec stylua --respect-ignores modules";
          };
          "plugin:lint:fmt" = {
            description = "Check Lua implementation module formatting.";
            exec = "exec stylua --respect-ignores --check modules";
          };
          "plugin:lint:lua" = {
            description = "Lint Lua implementation modules with Selene.";
            exec = "exec selene modules";
          };
          "plugin:lint:types" = {
            description = "Check Lua implementation module types with LuaLS.";
            exec = ''
              export LLS_LOG_PATH="${utils.stateFile "luals/plugin/log"}"
              export LLS_META_PATH="${utils.stateFile "luals/plugin/meta"}"
              exec lua-language-server --check=modules --configpath="${config.devenv.root}/plugin/.luarc.json"
            '';
          };
        };
      };
  };
}
