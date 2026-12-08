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
        postgrestPackage,
        utils,
        ...
      }:
      let
        stablePkgs = inputs.nixpkgs-stable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
        plugin = stablePkgs.callPackage ./package.nix { };
        pluginPostgres = stablePkgs.postgresql_18.withPackages (_: [ plugin ]);
        runtimeChecks = "nu scripts/plugin.nu regress";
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
        imports = [
          ../nix/services/postgres.nix
          ../nix/services/seaweedfs.nix
        ];
        packages = with pkgs; [
          uv
          python314
          curl
          hurl
          postgrestPackage
        ];
        outputs.plugin = plugin;
        outputs.pluginPostgres = pluginPostgres;
        outputs.pluginRegress = stablePkgs.runCommand "pg_data_proxy-regress" { } ''
          mkdir -p "$out"
          ${stablePkgs.postgresql_18.dev}/lib/pgxs/src/test/regress/pg_regress \
            --temp-instance="$TMPDIR/postgres" \
            --bindir=${pluginPostgres}/bin \
            --inputdir=${./tests/regress} \
            --outputdir="$out" \
            --encoding=UTF8 \
            --schedule=${./tests/regress/parallel_schedule}
        '';
        inputsFrom = [ plugin ];
        stdenv = lib.mkOverride 800 plugin.stdenv;

        env = {
          PLUGIN_POSTGRES_BIN = "${pluginPostgres}/bin";
          PG_REGRESS = "${stablePkgs.postgresql_18.dev}/lib/pgxs/src/test/regress/pg_regress";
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

        enterTest = ''
          (cd plugin && xmake verify)
          ${runtimeChecks}
          nu scripts/plugin.nu http
          nu scripts/plugin.nu reproduce-forced
          nu scripts/plugin.nu rollout
        '';

        tasks = {
          "plugin:test:rollout" = {
            description = "Rehearse SQL cutover and rollback on a primary and streaming standby.";
            exec = "nu scripts/plugin.nu rollout";
          };
          "plugin:test:http" = {
            description = "Run Hurl against the plugin, PostgreSQL and PostgREST.";
            exec = "nu scripts/plugin.nu http";
          };
          "plugin:repro:forced" = {
            description = "Require prompt rejection of forced DuckDB execution over a foreign table, with bounded deadlines.";
            exec = "nu scripts/plugin.nu reproduce-forced";
          };
          "plugin:test:runtime" = {
            description = "Run native pg_regress against the disposable pg_duckdb service.";
            exec = runtimeChecks;
          };
          # Diagnostics, not gate checks. They need podman and stay out of enterTest.
          "plugin:profile:scan" = {
            description = "Profile equivalent scan paths and the text conversion of each type.";
            exec = "nu scripts/plugin.nu profile-scan";
          };
          "plugin:profile:join" = {
            description = "Profile joins and embeds over foreign tables.";
            exec = "nu scripts/plugin.nu profile-join";
          };
          "plugin:profile:memory" = {
            description = "Measure the peak memory of a one-million-row scan.";
            exec = "nu scripts/plugin.nu profile-memory";
          };
        }
        // lib.mapAttrs (_: task: task // { cwd = "${config.devenv.root}/plugin"; }) {
          "plugin:format:lua" = {
            description = "Format Lua implementation modules, excluding xmake.lua.";
            exec = "exec stylua --respect-ignores modules";
          };
          "plugin:lint:fmt" = {
            before = [ "devenv:enterTest" ];
            description = "Check Lua implementation module formatting.";
            exec = "exec stylua --respect-ignores --check modules";
          };
          "plugin:lint:lua" = {
            before = [ "devenv:enterTest" ];
            description = "Lint Lua implementation modules with Selene.";
            exec = "exec selene modules";
          };
          "plugin:lint:types" = {
            before = [ "devenv:enterTest" ];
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
