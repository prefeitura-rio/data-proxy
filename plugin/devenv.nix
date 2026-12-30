{ ... }:
{
  profiles.plugin = {
    extends = [ "python" ];
    module =
      {
        config,
        lib,
        pkgs,
        plugin,
        postgrestPackage,
        utils,
        ...
      }:
      let
        inherit (plugin) postgres;
        extensions = plugin.pg_data_proxy_extensions;
        imageNames = [ "postgres" ] ++ map (name: "pg_data_proxy_${name}") (lib.attrNames extensions);
        regress = "nu scripts/plugin.nu regress";
        postgrest = "nu scripts/plugin.nu postgrest";

        checks = utils.mkChecks {
          profile = "plugin";
          files = "^(plugin/(src/.*|extensions/.*|pg_duckdb/.*|include/.*|Makefile|package\\.nix|[^/]+\\.sql|\\.clang-(format|tidy))|nix/(extensions/.*|images\\.nix|lib/(image|plugin)\\.nix))$";
          checks.sql = {
            description = "Lint the core and backend extension SQL scripts.";
            exec = "nu scripts/plugin.nu lint-sql";
            execIfModified = [
              "plugin/*.sql"
              "plugin/extensions/*/*.sql"
              "migrations/console/00057_backend_read_path.sql"
              "scripts/plugin.nu"
              ".sqlfluff"
            ];
          };
          checks.c = {
            description = "Build the images of the server and of every extension with independent C checks.";
            exec = "devenv build ${lib.concatMapStringsSep " " (name: "outputs.images.${name}") imageNames}";
            execIfModified = [
              "plugin/src/**"
              "plugin/extensions/**"
              "plugin/include/**"
              "plugin/Makefile"
              "plugin/package.nix"
              "plugin/pg_duckdb/**"
              "nix/extensions/**"
              "nix/images.nix"
              "nix/lib/image.nix"
              "nix/lib/plugin.nix"
              "plugin/.clang-format"
              "plugin/.clang-tidy"
            ];
          };
        };
      in
      {
        key = "data-proxy-plugin";

        imports = [
          ../nix/services/postgres.nix
          ../nix/services/seaweedfs.nix
        ];

        inputsFrom = [ postgres.pg_data_proxy ] ++ lib.attrValues extensions;

        stdenv = lib.mkOverride 800 postgres.pg_data_proxy.stdenv;

        packages = with pkgs; [
          curl
          hurl
          bear
          go-containerregistry
          postgrestPackage
        ];

        env = {
          PLUGIN_SHARED_FIXTURES = "${config.devenv.root}/plugin/tests/shared/fixtures";
          PG_ISOLATION_REGRESS = "${pkgs.postgresql_18.dev}/lib/pgxs/src/test/isolation/pg_isolation_regress";
          PG_REGRESS = "${pkgs.postgresql_18.dev}/lib/pgxs/src/test/regress/pg_regress";
        };

        inherit (checks) git-hooks;

        tasks =
          checks.tasks
          // {
            "plugin:test:regress" = {
              description = "Run the pg_regress and isolation suites on the test server.";
              exec = regress;
            };
            "plugin:test:postgrest" = {
              description = "Run the PostgREST suite on the test server.";
              exec = postgrest;
            };
            "plugin:push:postgres" = utils.mkPushTask {
              image = "postgres";
            };
            "plugin:compdb" = {
              description = "Write compile_commands.json for every plugin library.";
              exec = "bear -- make -B && bear --append -- make -B -C extensions/duckdb && make clean && make -C extensions/duckdb clean";
              cwd = "${config.devenv.root}/plugin";
            };
          }
          // lib.mapAttrs' (name: _: {
            name = "plugin:push:pg_data_proxy_${name}";
            value = utils.mkPushTask { image = "pg_data_proxy_${name}"; };
          }) extensions;

        enterTest = "${regress}\n${postgrest}";
      };
  };
}
