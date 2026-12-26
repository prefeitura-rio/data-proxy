{ ... }:
{
  profiles.proxy = {
    extends = [ "base" ];
    module =
      {
        pkgs,
        config,
        inputs,
        utils,
        ...
      }:
      let
        inherit (proxy) luaRuntime;

        proxyDir = "${config.devenv.root}/proxy";

        proxy = pkgs.callPackage ./package.nix {
          inherit utils;
          tableshapeSource = inputs.tableshape;
        };

        testLuaRuntime = luaRuntime.override (old: {
          extraLibs =
            old.extraLibs
            ++ (with pkgs.luajitPackages; [
              busted
              luassert
              lua-cjson
            ]);
        });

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
        inherit (checks) git-hooks;

        packages = with pkgs; [
          go-containerregistry
          openresty
          selene
          stylua
        ];

        languages.lua = {
          enable = true;
          package = testLuaRuntime;
          lsp = {
            enable = true;
            package = pkgs.lua-language-server;
          };
        };

        env = {
          LUA_PATH = "${proxyDir}/src/?.lua;${proxyDir}/?.lua;${proxyDir}/?/init.lua;${testLuaRuntime.luaPath};;";
          LUA_CPATH = "${testLuaRuntime.luaCpath};;";
          LLS_CHECK_LEVEL = "Hint";
          BUSTED_TYPES = "${luaTypes}/busted/library";
          LUASSERT_TYPES = "${luaTypes}/luassert/library";
          OPENRESTY_TYPES = "${luaTypes}/OpenResty/library";
          PENLIGHT_TYPES = "${inputs.penlight-types}/library";
        };

        images.proxy = proxy.image;

        tasks = checks.tasks // {
          "proxy:push:proxy" = utils.mkPushTask { image = "proxy"; };
        };

        enterTest = ''
          cd proxy
          resty --shdict 'proxy_settings 1m' --shdict 'proxy_inflight 1m' --shdict 'proxy_locks 1m' --shdict 'proxy_results 1m' tests/run.lua
        '';
      };
  };
}
