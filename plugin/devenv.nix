{ ... }:
{
  profiles.plugin = {
    extends = [ "base" ];
    module =
      {
        config,

        lib,
        pkgs,
        postgrestPackage,
        utils,
        ...
      }:
      let

        plugin = {
          pgDataProxyCore = pkgs.callPackage ./package.nix { };
          pgDataProxyDuckDB = pkgs.callPackage ./extensions/duckdb/package.nix { };
        };
        tests = pkgs.callPackage ./tests { core = plugin.pgDataProxyCore; };
        corePostgres = pkgs.postgresql_18.withPackages (_: [ plugin.pgDataProxyCore ]);
        coreTests = ''
          nu scripts/plugin.nu regress core
          nu scripts/plugin.nu http core
        '';
        duckdbTests = ''
          nu scripts/plugin.nu regress duckdb
          nu scripts/plugin.nu http duckdb
        '';
      in
      {
        key = "data-proxy-plugin";
        inputsFrom = [
          plugin.pgDataProxyCore
          plugin.pgDataProxyDuckDB
        ];
        stdenv = lib.mkOverride 800 plugin.pgDataProxyCore.stdenv;
        imports = [
          ../nix/services/postgres.nix
          ../nix/services/seaweedfs.nix
        ];
        packages = with pkgs; [
          curl
          hurl
          bear
          postgrestPackage
        ];
        env = {
          PLUGIN_POSTGRES_BIN = "${corePostgres}/bin";
          PLUGIN_TEST_BACKEND = "${tests.testBackend}/pg_data_proxy_test_backend.so";
          PLUGIN_SHARED_FIXTURES = "${config.devenv.root}/plugin/tests/shared/fixtures";
          PG_ISOLATION_REGRESS = "${pkgs.postgresql_18.dev}/lib/pgxs/src/test/isolation/pg_isolation_regress";
          PLUGIN_CORE_FIXTURES = "${config.devenv.root}/plugin/tests/core/regress/fixtures";
          PG_REGRESS = "${pkgs.postgresql_18.dev}/lib/pgxs/src/test/regress/pg_regress";
        };
        outputs = {
          inherit (plugin) pgDataProxyCore pgDataProxyDuckDB;
          pgDataProxyCoreTarball = tests.coreTarball;
          pgDataProxyDuckDBTarball = plugin.pgDataProxyDuckDB.passthru.tarball;
        };
        git-hooks.hooks.plugin-lint-c = utils.mkHook {
          profile = "plugin";
          task = "plugin:lint:c";
          files = "^(plugin/(src/.*|extensions/.*|include/.*|tests/(default\\.nix|shared/lib/.*)|Makefile|package\\.nix|\\.clang-(format|tidy))|nix/plugins\\.nix)$";
        };
        enterTest = coreTests + duckdbTests;
        tasks = {
          "plugin:lint:c" = {
            description = "Build validated core and DuckDB tarballs with independent C checks.";
            exec = "devenv build outputs.pgDataProxyCoreTarball outputs.pgDataProxyDuckDBTarball";
            before = [ "devenv:enterTest" ];
            execIfModified = [
              "plugin/src/**"
              "plugin/extensions/**"
              "plugin/include/**"
              "plugin/tests/**"
              "plugin/Makefile"
              "plugin/package.nix"
              "nix/plugins.nix"
              "plugin/.clang-format"
              "plugin/.clang-tidy"
            ];
          };
          "plugin:compdb" = {
            description = "Write compile_commands.json for both independent libraries.";
            exec = "bear -- make -B && bear --append -- make -B -C extensions/duckdb && make clean && make -C extensions/duckdb clean";
            cwd = "${config.devenv.root}/plugin";
          };
          "plugin:test:core" = {
            description = "Test core pg_regress, PostgREST and isolation without pg_duckdb.";
            exec = coreTests;
          };
          "plugin:test:duckdb" = {
            description = "Test DuckDB pg_regress, cancellation and PostgREST on native PostgreSQL.";
            exec = duckdbTests;
          };
        };
      };
  };
}
