{ ... }:
{
  profiles.sync = {
    extends = [
      "base"
      "python"
    ];
    module =
      {
        config,
        data,
        lib,
        postgrestPackage,
        utils,
        ...
      }:
      let
        serverPort = config.processes.pg.ports.main.value or 15432;
        storagePort = config.processes.s3.ports.main.value or 18333;
        pythonInputs = [
          "sync/**/*.py"
          "sync/pyproject.toml"
          "sync/uv.lock"
        ];
      in
      {
        key = "data-proxy-sync";
        imports = [
          ../nix/services/postgres.nix
          ../nix/services/seaweedfs.nix
        ];

        packages = [ postgrestPackage ];

        env = lib.mapAttrs (_: lib.mkDefault) {
          TEST_POSTGRES_PORT = toString serverPort;
          TEST_POSTGRES_CONTAINER = utils.container "pg";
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

        git-hooks.hooks = {
          sync-lint-py = utils.mkHook {
            profile = "sync";
            task = "sync:lint:py";
            files = "^sync/.*\\.py$";
          };
          sync-lint-fmt = utils.mkHook {
            profile = "sync";
            task = "sync:lint:fmt";
            files = "^sync/.*\\.py$";
          };
          sync-lint-sql = utils.mkHook {
            profile = "sync";
            task = "sync:lint:sql";
            files = "^((sync|chart/files/templates|migrations)/.*\\.sql|migrations/\\.sqlfluff)$";
          };
        };

        languages.helm = {
          enable = true;
          lsp.enable = lib.mkDefault false;
        };

        tasks = {
          "sync:setup:db" = {
            exec = "nu scripts/db.nu";
            description = "Create the databases of the sync tests.";
            after = [ (utils.processTask "pg") ];
            wantedBy = [ (utils.processTask "pg") ];
          };
          "sync:lint:fmt" = {
            exec = "uv run --frozen ruff format --check src tests";
            description = "Check the format of the sync code.";
            cwd = "sync";
            before = [ "devenv:enterTest" ];
            execIfModified = pythonInputs;
          };
          "sync:lint:py" = {
            description = "Run Python lint and type checks in parallel.";
            before = [ "devenv:enterTest" ];
            after = [
              "sync:lint:ruff"
              "sync:lint:types"
              "sync:lint:unused"
            ];
          };
          "sync:lint:ruff" = {
            description = "Lint the sync code.";
            cwd = "sync";
            exec = "uv run --frozen ruff check src tests";
            execIfModified = pythonInputs;
          };
          "sync:lint:types" = {
            description = "Check Python types.";
            cwd = "sync";
            exec = "uv run --frozen pyrefly check";
            execIfModified = pythonInputs;
          };
          "sync:lint:unused" = {
            description = "Check unused Python code.";
            cwd = "sync";
            exec = "uv run --frozen vulture --min-confidence 60 src tests";
            execIfModified = pythonInputs;
          };
          "sync:lint:sql" = {
            description = "Lint the SQL templates and the migrations.";
            before = [ "devenv:enterTest" ];
            exec = ''
              uv run --frozen --project sync sqlfluff lint --dialect postgres sync/src/sync/templates/postgres chart/files/templates sync/tests/templates/postgres
              uv run --frozen --project sync sqlfluff lint --dialect postgres --templater placeholder migrations
              goose -dir migrations/console validate
              goose -dir migrations/ducklake validate
              uv run --frozen --project sync sqlfluff lint --dialect duckdb sync/src/sync/templates/duckdb sync/tests/templates/duckdb sync/tests/templates/bigquery
              uv run --frozen --project sync sqlfluff lint --dialect bigquery sync/src/sync/templates/bigquery
            '';
            execIfModified = [
              ".sqlfluff"
              ".sqlfluffignore"
              "sync/pyproject.toml"
              "sync/uv.lock"
              "chart/files/templates/**/*.sql"
              "sync/**/*.sql"
              "migrations/*/*.sql"
              "migrations/.sqlfluff"
            ];
          };
        };

        scripts.seed = {
          description = "Seed synthetic BigQuery data for the sync service.";
          exec = ''
            uv run --project sync python scripts/seed.py "$@"
          '';
        };

        enterTest = ''
          uv run --directory sync --frozen pytest tests/unit
          uv run --directory sync --frozen pytest tests/database --numprocesses auto --maxprocesses 4
          uv run --directory sync --frozen pytest tests/integration --numprocesses auto --maxprocesses 4
        '';
      };
  };
}
