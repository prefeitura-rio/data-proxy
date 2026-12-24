{ ... }:
{
  profiles.proxy = {
    extends = [ "lua" ];
    module =
      {
        pkgs,
        lib,
        config,
        data,
        inputs,
        utils,
        ...
      }:
      let
        proxyDir = "${config.devenv.root}/proxy";

        proxy = import ./package.nix {
          inherit lib pkgs utils;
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

        instanceDefaults = {
          maxInflight = 0;
          console = false;
        };

        instances =
          lib.mapAttrs
            (
              name: instance:
              let
                settings = instanceDefaults // instance;
              in
              settings
              // {
                allocations = lib.mapAttrs (_: port: { allocate = port; }) (
                  {
                    main = settings.base;
                    postgrest = settings.base + 1;
                    admin = settings.base + 3;
                  }
                  // lib.optionalAttrs (settings ? redisPort) { redis = settings.redisPort; }
                );
                port = key: toString (data.port name key);
                host = key: "127.0.0.1:${toString (data.port name key)}";
              }
            )
            {
              proxy.base = 18080;
              proxy-redis-down = {
                base = 18090;
                redisPort = 18399;
              };
              proxy-limited = {
                base = 18100;
                maxInflight = 1;
              };
              proxy-reload = {
                base = 18110;
                console = true;
              };
            };

        nginxConf =
          instance:
          pkgs.replaceVars ./tests/integration/fixtures/nginx.conf {
            sync_json = "${proxyDir}/tests/integration/fixtures/sync.json";
            proxy_port = instance.port "main";
            postgrest_port = instance.port "postgrest";
            redis_port =
              if instance ? redisPort then instance.port "redis" else toString (data.port "redis" "main");
            max_inflight = toString instance.maxInflight;
            admin_port = instance.port "admin";
            config_url = lib.optionalString instance.console "http://${instance.host "postgrest"}/rpc/current";
          };

        mkNginx =
          name: instance:
          utils.mkProcess {
            command = [
              (lib.getExe' pkgs.openresty "nginx")
              "-p"
              (utils.stateFile name)
              "-c"
              (utils.stateFile "${name}/nginx.conf")
              "-g"
              "daemon off;"
            ];
          }
          // {
            cwd = proxyDir;
            ports = instance.allocations;
            after = [ (utils.processTask "redis") ];
            ready = utils.probes.http {
              port = data.port name "main";
              path = "/health";
            };
          };

        hurlVariables = lib.concatMapAttrs (
          name: instance:
          let
            suffix = lib.replaceStrings [ "-" ] [ "_" ] (lib.removePrefix "proxy" name);
          in
          {
            "HURL_VARIABLE_host${suffix}" = instance.host "main";
            "HURL_VARIABLE_admin${suffix}" = instance.host "admin";
            "HURL_VARIABLE_upstream${suffix}" = instance.host "postgrest";
          }
        ) instances;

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
        imports = [ ../nix/services/redis.nix ];

        packages = with pkgs; [ go-containerregistry ];
        languages.lua.package = lib.mkForce testLua;

        env = hurlVariables // {
          LUA_PATH = "${proxyDir}/src/?.lua;${runtime.luaPath};;";
          LUA_CPATH = "${runtime.luaCpath};;";
          BUSTED_TYPES = "${luaTypes}/busted/library";
          LUASSERT_TYPES = "${luaTypes}/luassert/library";
          OPENRESTY_TYPES = "${luaTypes}/OpenResty/library";
          PENLIGHT_TYPES = "${inputs.penlight-types}/library";
        };

        images.proxy = proxy.image;

        processes = lib.mapAttrs mkNginx instances;

        files = lib.mergeAttrsList (
          lib.mapAttrsToList (
            name: instance: utils.fileEntry "${name}/nginx.conf" { source = nginxConf instance; }
          ) instances
        );

        inherit (checks) git-hooks;

        tasks = checks.tasks // {
          "proxy:push:proxy" = utils.mkPushTask { image = "proxy"; };
        };

        enterTest = ''
          set -e
          (cd proxy && busted --helper=tests.unit.helpers --lpath='?.lua;?/init.lua' tests/unit)
          ${lib.getExe pkgs.hurl} --test --max-time 30 proxy/tests/integration/*.hurl
        '';
      };
  };
}
