{ ... }:
{
  profiles.proxy = {
    extends = [ "base" ];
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
        luaTypes = "${pkgs.lua-language-server}/share/lua-language-server/meta/3rd";
        instances = {
          proxy = {
            ports = {
              main = 18080;
              postgrest = 18081;
              admin = 18083;
            };
            maxInflight = 0;
            console = false;
          };
          proxy-redis-down = {
            ports = {
              main = 18090;
              postgrest = 18091;
              admin = 18093;
              redis = 18399;
            };
            maxInflight = 0;
            console = false;
            startAfter = "proxy";
          };
          proxy-limited = {
            ports = {
              main = 18100;
              postgrest = 18101;
              admin = 18103;
            };
            maxInflight = 1;
            console = false;
            startAfter = "proxy-redis-down";
          };
          proxy-reload = {
            ports = {
              main = 18110;
              postgrest = 18111;
              admin = 18113;
            };
            maxInflight = 0;
            console = true;
            startAfter = "proxy-limited";
          };
        };

        host = name: key: "127.0.0.1:${toString (data.port name key)}";

        renderConf =
          name: instance:
          let
            replacements = {
              "__RUN_DIR__" = utils.stateFile name;
              "__ROOT__" = config.devenv.root;
              "__LUALIB__" = "${pkgs.openresty}/lualib";
              "__SYNC_JSON__" = "${config.devenv.root}/proxy/tests/integration/fixtures/sync.json";
              "__PROXY_PORT__" = toString (data.port name "main");
              "__POSTGREST_PORT__" = toString (data.port name "postgrest");
              "__REDIS_PORT__" = toString (
                if instance.ports ? redis then data.port name "redis" else data.port "redis" "main"
              );
              "__MAX_INFLIGHT__" = toString instance.maxInflight;
              "__ADMIN_PORT__" = toString (data.port name "admin");
              "__CONFIG_URL__" = lib.optionalString instance.console "http://${host name "postgrest"}/rpc/config";
            };
          in
          lib.replaceStrings (lib.attrNames replacements) (lib.attrValues replacements) (
            builtins.readFile ./tests/integration/fixtures/nginx.conf
          );

        mkNginx =
          name: instance:
          utils.mkProcess {
            command = [
              "lx"
              "--no-luarc"
              "--lua-version"
              "jit"
              "exec"
              "--no-loader"
              "--"
              (lib.getExe' pkgs.openresty "nginx")
              "-p"
              (utils.stateFile name)
              "-c"
              (utils.stateFile "${name}.conf")
              "-g"
              "daemon off;"
            ];
          }
          // {
            cwd = "${config.devenv.root}/proxy";
            ports = lib.mapAttrs (_: base: { allocate = base; }) instance.ports;
            after = [
              (utils.processTask "redis")
            ]
            ++ lib.optional (instance ? startAfter) (utils.processTask instance.startAfter);
            ready = utils.probes.http {
              port = data.port name "main";
              path = "/health";
            };
          };

        setupTasks = lib.mapAttrs' (
          name: _:
          lib.nameValuePair "proxy:setup:${name}" (
            utils.mkTask {
              command = [
                "mkdir"
                "--parents"
                (utils.stateFile name)
              ];
            }
            // {
              description = "Create the run folder of ${name}.";
              before = [ (utils.processTask name) ];
            }
          )
        ) instances;
      in
      {
        key = "data-proxy-proxy";
        imports = [ ../nix/services/redis.nix ];

        stdenv = lib.mkOverride 900 pkgs.stdenv;

        env = {
          HURL_VARIABLE_admin = host "proxy" "admin";
          HURL_VARIABLE_admin_reload = host "proxy-reload" "admin";
          HURL_VARIABLE_console_reload = host "proxy-reload" "postgrest";
          HURL_VARIABLE_host = host "proxy" "main";
          HURL_VARIABLE_host_limited = host "proxy-limited" "main";
          HURL_VARIABLE_host_redis_down = host "proxy-redis-down" "main";
          HURL_VARIABLE_host_reload = host "proxy-reload" "main";
          HURL_VARIABLE_upstream = host "proxy" "postgrest";
          BUSTED_TYPES = "${luaTypes}/busted/library";
          LLS_CHECK_LEVEL = "Hint";
          LLS_LOG_PATH = utils.stateFile "luals/log";
          LLS_META_PATH = utils.stateFile "luals/meta";
          LPEG_TYPES = "${inputs.lpeg-types}/library";
          LUASSERT_TYPES = "${luaTypes}/luassert/library";
          OPENRESTY_TYPES = "${luaTypes}/OpenResty/library";
          PENLIGHT_TYPES = "${inputs.penlight-types}/library";
        };

        packages = with pkgs; [
          lux-cli
          stylua
          selene
        ];

        languages.lua = {
          enable = true;
          package = pkgs.luajit;
          lsp = {
            enable = true;
            package = pkgs.lua-language-server;
          };
        };

        git-hooks.hooks = {
          proxy-lint-lua = utils.mkHook {
            profile = "proxy";
            task = "proxy:lint:lua";
            files = "^proxy/.*\\.(lua|toml|yaml)$";
          };
          proxy-lint-fmt = utils.mkHook {
            profile = "proxy";
            task = "proxy:lint:fmt";
            files = "^proxy/.*\\.lua$";
          };
          proxy-typecheck = utils.mkHook {
            profile = "proxy";
            task = "proxy:lint:types";
            files = "^proxy/(.*\\.(lua|nix)|\\.luarc\\.json)$|^devenv\\.(yaml|lock)$";
          };
        };

        tasks = setupTasks // {
          "proxy:install:rocks" =
            utils.mkTask {
              command = [
                "nu"
                "scripts/lux.nu"
              ];
            }
            // {
              description = "Install the locked Lua rocks of the proxy.";
              before = [ "devenv:enterShell" ];
              execIfModified = utils.mkInputs [
                "proxy/lux.toml"
                "proxy/lux.lock"
                "scripts/lux.nu"
              ];
            };
          "proxy:lint:fmt" =
            utils.mkTask {
              command = [
                "stylua"
                "--check"
                "src"
                "tests"
              ];
              packages = [ pkgs.stylua ];
            }
            // {
              description = "Check Lua formatting with StyLua.";
              cwd = "${config.devenv.root}/proxy";
              execIfModified = utils.mkInputs [
                "proxy/**/*.lua"
                "proxy/.stylua.toml"
              ];
            };
          "proxy:lint:lua" =
            utils.mkTask {
              command = [
                "selene"
                "src"
                "tests"
              ];
              packages = [ pkgs.selene ];
            }
            // {
              description = "Lint Lua with Selene.";
              cwd = "${config.devenv.root}/proxy";
              execIfModified = utils.mkInputs [
                "proxy/src/**/*.lua"
                "proxy/tests/**/*.lua"
                "proxy/selene.toml"
                "proxy/openresty.yaml"
              ];
            };
          "proxy:lint:types" =
            utils.mkTask {
              command = [
                "lua-language-server"
                "--check=."
              ];
              packages = [ pkgs.lua-language-server ];
            }
            // {
              description = "Check Lua types with LuaLS.";
              cwd = "${config.devenv.root}/proxy";
              execIfModified = utils.mkInputs [
                "proxy/**/*.lua"
                "proxy/.luarc.json"
                "proxy/devenv.nix"
                "devenv.yaml"
                "devenv.lock"
              ];
            };
        };

        files = lib.mergeAttrsList (
          lib.mapAttrsToList (
            name: instance: utils.fileEntry "${name}.conf" { text = renderConf name instance; }
          ) instances
        );

        processes = lib.mapAttrs mkNginx instances;

        enterTest = ''
          set -e
          nu scripts/lux.nu test
          ${lib.getExe pkgs.hurl} --test --max-time 30 proxy/tests/integration/*.hurl
        '';
      };
  };
}
