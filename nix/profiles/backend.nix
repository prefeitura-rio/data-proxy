{ ... }:
{
  profiles.backend = {
    extends = [
      "base"
      "python"
    ];
    module =
      {
        config,
        data,
        lib,
        pkgs,
        utils,
        ...
      }:
      let
        inherit (data.credentials) postgres storage;
        inherit (data) urls;
        appDatabase = data.databases.app;
        catalogDatabase = data.databases.catalog;
        postgresPort = data.port "pg" "main";
        uv = [
          "uv"
          "run"
          "--frozen"
          "--project"
          "sync"
        ];
        setupEnv = {
          AUTH_ANON_ROLE = postgres.roles.anon;
          AWS_ACCESS_KEY_ID = storage.admin.accessKey;
          AWS_SECRET_ACCESS_KEY = storage.admin.secretKey;
          AUTH_SERVING_ROLE = postgres.roles.serving;
          AUTH_SIGNER_ROLE = postgres.roles.signer;
          AUTH_USER_ROLE = postgres.roles.user;
          CATALOG_PORT = postgresPort;
          DBOS_APPLICATION_NAME = "data-proxy-sync";
          DBOS_SYSTEM_DATABASE_URL = utils.postgresUrl { database = appDatabase; };
          DBOS_SYSTEM_SCHEMA = "dbos";
          DUCKDB_PASSWORD = postgres.passwords.duckdb;
          DUCKLAKE_ADMIN_URL = utils.postgresUrl { database = catalogDatabase; };
          DUCKLAKE_CATALOG_PATH = "ducklake";
          DUCKLAKE_CATALOG_URL = utils.postgresUrl { database = catalogDatabase; };
          PGDATABASE = appDatabase;
          PGHOST = "127.0.0.1";
          PGPASSWORD = postgres.password;
          PGPORT = postgresPort;
          PGUSER = postgres.user;
          PG_DATABASE_URL = utils.postgresUrl { database = appDatabase; };
          PROVISION_ALL = "true";
          RBAC_FILE = "${config.devenv.root}/migrations/rbac.json";
          S3_ACCESS_KEY = storage.admin.accessKey;
          S3_BOOTSTRAP_RETRY = "2sec";
          S3_BOOTSTRAP_TIMEOUT = "2min";
          S3_BUCKET = data.bucket;
          S3_CORS_ORIGINS = urls.nb;
          S3_ENDPOINT = "127.0.0.1:${toString (data.port "s3" "main")}";
          S3_SECRET_KEY = storage.admin.secretKey;
          S3_USE_SSL = "false";
          SYNC_CONFIG_PATH = pkgs.runCommandWith {
            name = "sync.json";
            derivationArgs = {
              realBuilder = lib.getExe pkgs.nushell;
              args = [
                "--no-config-file"
                "--commands"
                ''
                  open ${../../k3d/values/data-proxy.yaml} | get sync.config | to json | save --raw $env.out
                ''
              ];
            };
          } "";
        };
      in
      {
        imports = [
          ../services/keycloak.nix
          ../services/postgres.nix
          ../services/postgrest.nix
          ../services/seaweedfs.nix
        ];
        packages = [ pkgs.rclone ];
        files = utils.fileEntry "init.sql" {
          text = ''
            CREATE DATABASE ${appDatabase};
            CREATE DATABASE ${catalogDatabase};
            CREATE ROLE duckdb LOGIN PASSWORD '${postgres.passwords.duckdb}';
            CREATE ROLE rbac NOLOGIN;
            GRANT rbac TO ${postgres.user};
            CREATE ROLE ${postgres.roles.user} NOLOGIN;
            CREATE ROLE ${postgres.roles.anon} NOLOGIN;
            CREATE ROLE ${postgres.roles.serving} LOGIN NOINHERIT PASSWORD '${postgres.passwords.serving}';
            CREATE ROLE ${postgres.roles.signer} LOGIN NOINHERIT PASSWORD '${postgres.passwords.signer}';
            ALTER DATABASE ${appDatabase} SET duckdb.unsafe_allow_execution_inside_functions = 'on';
            ALTER DATABASE ${appDatabase} SET duckdb.unsafe_allow_mixed_transactions = 'on';
          '';
        };
        tasks."backend:setup:stack" = {
          description = "Initialize backend databases, storage, roles and test fixtures.";
          cwd = config.devenv.root;
          env = lib.mapAttrs (_: toString) setupEnv;
          after = [
            "devenv:files"
            (utils.processTask "pg")
            (utils.processTask "s3")
          ];
          before = [ (utils.processTask "pgrest") ];
          exec = lib.getExe (
            pkgs.writeShellApplication {
              name = "backend-setup-stack";
              text = ''
                psql --no-psqlrc --set=ON_ERROR_STOP=1 --dbname=postgres --file=${lib.escapeShellArg (utils.stateFile "init.sql")}
                nu chart/files/scripts/create-s3-bucket.nu
                ${lib.concatStringsSep " " uv} dbos migrate --sys-db-url "''${DBOS_SYSTEM_DATABASE_URL:?}" --schema dbos
                RBAC_RULES="$(base64 --wrap=0 migrations/rbac.json)" goose -dir migrations/console postgres "''${PG_DATABASE_URL:?}" up
                goose -dir migrations/ducklake postgres "''${DUCKLAKE_ADMIN_URL:?}" up
                nu chart/files/scripts/configure-ducklake.nu
                nu chart/files/scripts/import-config.nu
                nu chart/files/scripts/provision.nu
                ${lib.concatStringsSep " " uv} python sync/tests/seeds/console.py
              '';
            }
          );
        };
        processes.control-worker =
          utils.mkProcess {
            command = uv ++ [
              "python"
              "-m"
              "sync.dbos.main"
            ];
            env = setupEnv // {
              LISTEN_QUEUES = "control,schedules";
            };
          }
          // {
            cwd = config.devenv.root;
            after = [ "backend:setup:stack" ];
            ready = utils.probes.command [
              "psql"
              (utils.postgresUrl { database = appDatabase; })
              "--no-psqlrc"
              "--quiet"
              "--command"
              "SELECT 1 / count(*) FROM dbos.queues WHERE name = 'control'"
            ];
          };
      };
  };
}
