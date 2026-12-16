{ ... }:
{
  profiles.plugin = {
    extends = [ "base" ];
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
      in
      {
        key = "data-proxy-plugin";
        inputsFrom = [ plugin ];
        stdenv = lib.mkOverride 800 plugin.stdenv;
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
          PLUGIN_POSTGRES_BIN = "${pluginPostgres}/bin";
          PLUGIN_TEST_BACKEND = "${plugin.passthru.testBackend}/pg_data_proxy_test_backend.so";
          PG_REGRESS = "${stablePkgs.postgresql_18.dev}/lib/pgxs/src/test/regress/pg_regress";
        };

        outputs = {
          inherit plugin pluginPostgres;
          pluginTarball = plugin.passthru.tarball;
          pluginTestBackend = plugin.passthru.testBackend;
          pluginChecks = stablePkgs.linkFarmFromDrvs "pg_data_proxy-checks" (
            lib.attrValues plugin.passthru.checks ++ [ plugin.passthru.testBackend ]
          );
          pluginRegress = stablePkgs.runCommand "pg_data_proxy-regress" { } ''
            mkdir -p "$out"
            export PLUGIN_TEST_BACKEND=${plugin.passthru.testBackend}/pg_data_proxy_test_backend.so
            ${stablePkgs.postgresql_18.dev}/lib/pgxs/src/test/regress/pg_regress \
              --temp-instance="$TMPDIR/postgres" \
              --bindir=${pluginPostgres}/bin \
              --inputdir=${./tests/regress} \
              --outputdir="$out" \
              --encoding=UTF8 \
              --schedule=${./tests/regress/parallel_schedule}
          '';
        };

        git-hooks.hooks.plugin-lint-c = utils.mkHook {
          profile = "plugin";
          task = "plugin:lint:c";
          files = "^plugin/(src/.*|extensions/.*|include/.*|tests/lib/.*|Makefile|package\\.nix|\\.clang-(format|tidy))$";
        };

        enterTest = ''
          ${runtimeChecks}
          nu scripts/plugin.nu cancel
          nu scripts/plugin.nu http
          nu scripts/plugin.nu rollout
        '';

        tasks = {
          "plugin:lint:c" = {
            description = "Check the C code with clang-format, clang-tidy and Cppcheck.";
            exec = "devenv build outputs.pluginChecks";
            before = [ "devenv:enterTest" ];
            execIfModified = [
              "plugin/src/**"
              "plugin/extensions/**"
              "plugin/Makefile"
              "plugin/package.nix"
              "plugin/.clang-format"
              "plugin/.clang-tidy"
            ];
          };
          "plugin:compdb" = {
            description = "Write plugin/compile_commands.json for editors. Not part of any check.";
            exec = "bear -- make -B && make clean";
            cwd = "${config.devenv.root}/plugin";
          };
          "plugin:test:cancel" = {
            description = "Cancel and terminate a long DuckDB scan within a deadline.";
            exec = "nu scripts/plugin.nu cancel";
          };
          "plugin:test:rollout" = {
            description = "Rehearse SQL cutover and rollback on a primary and streaming standby.";
            exec = "nu scripts/plugin.nu rollout";
          };
          "plugin:test:http" = {
            description = "Run Hurl against the plugin, PostgreSQL and PostgREST.";
            exec = "nu scripts/plugin.nu http";
          };
          "plugin:test:runtime" = {
            description = "Run native pg_regress against the disposable pg_duckdb service.";
            exec = runtimeChecks;
          };
        };
      };
  };
}
