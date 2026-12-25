{ ... }:
{
  profiles.sync = {
    extends = [ "base" ];
    module =
      {
        config,
        data,
        inputs,
        lib,
        pkgs,
        postgrestPackage,
        utils,
        ...
      }:
      let
        sync = pkgs.callPackage ./package.nix { inherit inputs utils; };
        serverPort = config.processes.pg.ports.main.value or 15432;
        storagePort = config.processes.s3.ports.main.value or 18333;
        checks = utils.mkChecks {
          profile = "sync";
          files = "^(sync/.*\\.(py|sql)|migrations/.*\\.sql|migrations/\\.sqlfluff)$";
          checks = {
            fmt = {
              description = "Check the format of the sync code.";
              exec = "uv run --frozen ruff format --check src tests";
              cwd = "sync";
            };
            ruff = {
              description = "Lint the sync code.";
              exec = "uv run --frozen ruff check src tests";
              cwd = "sync";
            };
            types = {
              description = "Check Python types.";
              exec = "uv run --frozen pyrefly check";
              cwd = "sync";
              execIfModified = [
                "sync/**/*.py"
                "sync/pyproject.toml"
                "sync/uv.lock"
              ];
            };
            unused = {
              description = "Check unused Python code.";
              exec = "uv run --frozen vulture --min-confidence 60 src tests";
              cwd = "sync";
            };
            sql = {
              description = "Lint the SQL templates and the migrations.";
              exec = lib.getExe (
                pkgs.writeShellApplication {
                  name = "sync-lint-sql";
                  text = ''
                    uv run --frozen --project sync sqlfluff lint --dialect postgres sync/src/sync/templates/postgres sync/tests/templates/postgres
                    uv run --frozen --project sync sqlfluff lint --dialect postgres --templater placeholder migrations
                    goose -dir migrations/bootstrap -table goose_bootstrap validate
                    goose -dir migrations/console validate
                    goose -dir migrations/ducklake validate
                    uv run --frozen --project sync sqlfluff lint --dialect duckdb sync/src/sync/templates/duckdb sync/tests/templates/duckdb
                    uv run --frozen --project sync sqlfluff lint --dialect bigquery sync/src/sync/templates/bigquery
                  '';
                }
              );
              execIfModified = [
                ".sqlfluff"
                ".sqlfluffignore"
                "sync/pyproject.toml"
                "sync/uv.lock"
                "sync/**/*.sql"
                "migrations/*/*.sql"
                "migrations/.sqlfluff"
              ];
            };
          };
        };
      in
      {
        imports = [
          ../nix/python.nix
          ../nix/services/bigquery
          ../nix/services/postgres.nix
          ../nix/services/seaweedfs.nix
        ];

        packages = [
          pkgs.squawk
          postgrestPackage
        ];

        env = lib.mapAttrs (_: lib.mkDefault) {
          TEST_POSTGRES_PORT = toString serverPort;
          TEST_S3_ENDPOINT = "127.0.0.1:${toString storagePort}";
          TEST_S3_ACCESS_KEY = data.credentials.storage.admin.accessKey;
          TEST_S3_SECRET_KEY = data.credentials.storage.admin.secretKey;
          S3_BUCKET = "test-bucket";
          S3_ACCESS_KEY = data.credentials.storage.admin.accessKey;
          S3_SECRET_KEY = data.credentials.storage.admin.secretKey;
          PG_DATABASE_URL = utils.postgresUrl {
            database = "test";
            inherit serverPort;
          };
          DBOS_SYSTEM_DATABASE_URL = utils.postgresUrl {
            database = "test";
            inherit serverPort;
          };
          DUCKLAKE_CATALOG_URL = utils.postgresUrl {
            database = "ducklake";
            inherit serverPort;
          };
          SCHEMA_WRITERS = ''{"writers":{"test":"postgresql://test"}}'';
          STREAM_INTERVAL_SECONDS = "0.01";
        };

        images.sync = sync.image;

        inherit (checks) git-hooks;

        languages.helm = {
          enable = true;
          lsp.enable = lib.mkDefault false;
        };

        tasks = checks.tasks // {
          "sync:push:sync" = utils.mkPushTask { image = "sync"; };
          "sync:setup:db" = {
            exec = "nu scripts/db.nu";
            description = "Create the databases of the sync tests.";
            after = [ (utils.processTask "pg") ];
            wantedBy = [ (utils.processTask "pg") ];
          };
        };

        enterTest = ''
          uv run --directory sync --frozen pytest tests/unit
          uv run --directory sync --frozen pytest tests/database --numprocesses auto --maxprocesses 4
          uv run --directory sync --frozen pytest tests/integration --numprocesses auto --maxprocesses 4
        '';
      };
  };
}
