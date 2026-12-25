{ ... }:
{
  profiles.proxy = {
    extends = [ "lua" ];
    module =
      {
        pkgs,
        lib,
        config,
        inputs,
        utils,
        ...
      }:
      let
        proxyDir = "${config.devenv.root}/proxy";

        proxy = pkgs.callPackage ./package.nix {
          inherit utils;
          tableshapeSource = inputs.tableshape;
        };

        inherit (proxy) runtime;

        testLua = pkgs.luajit.withPackages (
          lua:
          proxy.runtimePackages
          ++ [
            lua.busted
            lua.luassert
            lua.lua-cjson
          ]
        );

        luaTypes = "${pkgs.lua-language-server}/share/lua-language-server/meta/3rd";

        checks = utils.mkChecks {
          profile = "proxy";
          files = "^proxy/";
          checks = {
            fmt = {
              description = "Check Lua formatting with StyLua.";
              exec = "stylua --check src tests";
              cwd = proxyDir;
            };
            lua = {
              description = "Lint Lua with Selene.";
              exec = "selene src tests";
              cwd = proxyDir;
            };
            types = {
              description = "Check Lua types with LuaLS.";
              exec = ''
                export LLS_LOG_PATH="${utils.stateFile "luals/proxy/log"}"
                export LLS_META_PATH="${utils.stateFile "luals/proxy/meta"}"
                exec lua-language-server --check=.
              '';
              cwd = proxyDir;
            };
          };
        };
      in
      {
        packages = with pkgs; [
          go-containerregistry
          openresty
        ];

        languages.lua.package = lib.mkForce testLua;

        env = {
          LUA_PATH = "${proxyDir}/src/?.lua;${runtime.luaPath};;";
          LUA_CPATH = "${runtime.luaCpath};;";
          BUSTED_TYPES = "${luaTypes}/busted/library";
          LUASSERT_TYPES = "${luaTypes}/luassert/library";
          OPENRESTY_TYPES = "${luaTypes}/OpenResty/library";
          PENLIGHT_TYPES = "${inputs.penlight-types}/library";
          PROXY_TEST_LUA_PATH = "${proxyDir}/src/?.lua;${proxyDir}/?.lua;${proxyDir}/?/init.lua;${testLua.luaPath};;";
          PROXY_TEST_LUA_CPATH = "${testLua.luaCpath};;";
        };

        images.proxy = proxy.image;

        inherit (checks) git-hooks;

        tasks = checks.tasks // {
          "proxy:push:proxy" = utils.mkPushTask { image = "proxy"; };
        };

        enterTest = ''
          cd proxy
          LUA_PATH="$PROXY_TEST_LUA_PATH" LUA_CPATH="$PROXY_TEST_LUA_CPATH" resty \
            --shdict 'proxy_settings 1m' --shdict 'proxy_inflight 1m' --shdict 'proxy_locks 1m' --shdict 'proxy_results 1m' \
            tests/run.lua
        '';
      };
  };
}
