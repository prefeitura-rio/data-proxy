{ ... }:
{
  profiles.console = {
    extends = [ "python" ];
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
        console = pkgs.callPackage ./package.nix { };
        inherit (data.credentials) postgres storage;
        inherit (data) urls;
        appPort = data.port "console" "main";
        gatewayPort = data.port "gateway" "main";
        catalogDatabase = data.databases.catalog;
        appDatabase = data.databases.app;
        uiDir = "${config.devenv.root}/console/ui";
        notebooksDir = "${config.devenv.root}/console/notebooks";

        consoleEnv = {
          COOKIE_SECRET = "test-cookie-secret-test-cookie-secret";
          GRANT_TTL_SECONDS = "30";
          NOTEBOOK_ORIGIN = urls.nb;
          OIDC_CLIENT_ID = "data-proxy-console-web";
          OIDC_CLIENT_SECRET = "test-secret";
          OIDC_ISSUER = urls.issuer;
          ORIGIN = urls.console;
          PORT = toString appPort;
          POSTGREST_URL = urls.pgrest;
          PROTOCOL_HEADER = "x-forwarded-proto";
          S3_ACCESS_KEY = storage.reader.accessKey;
          S3_ADMIN_ACCESS_KEY = storage.admin.accessKey;
          S3_ADMIN_SECRET_KEY = storage.admin.secretKey;
          S3_BUCKET = data.bucket;
          S3_ENDPOINT = urls.s3;
          S3_REGION = "us-east-1";
          S3_SECRET_KEY = storage.reader.secretKey;
          CATALOG_URL = utils.postgresUrl {
            database = catalogDatabase;
            user = postgres.roles.signer;
            password = postgres.passwords.signer;
          };
        };

        uiInputs = [
          "console/ui/package.json"
          "console/ui/pnpm-lock.yaml"
          "console/ui/tsconfig.json"
          "console/ui/vite.config.ts"
          "console/ui/.npmrc"
          "console/ui/src/**/*.ts"
          "console/ui/src/**/*.svelte"
          "console/ui/src/**/*.svg"
          "console/ui/src/**/*.html"
          "console/ui/src/**/*.css"
          "console/ui/tests/**/*.ts"
          "console/ui/tests/**/*.feature"
        ];

        notebookInputs = [
          "console/notebooks/*.ts"
          "console/notebooks/tsconfig.json"
          "console/notebooks/package.json"
          "console/notebooks/pnpm-lock.yaml"
          "console/notebooks/pnpm-workspace.yaml"
          "console/notebooks/src/**/*.css"
          "console/notebooks/src/**/*.ts"
        ];

        checks = utils.mkChecks {
          profile = "console";
          files = "^console/(ui|notebooks)/.*\\.(ts|js|mjs|svelte|css|json|md)$";
          checks = {
            "ui:code" = {
              description = "Lint the console app.";
              exec = "pnpm lint";
              cwd = uiDir;
              after = [ "console:install:ui" ];
            };
            "ui:types" = {
              description = "Check console types.";
              exec = "pnpm check";
              cwd = uiDir;
              after = [ "console:install:ui" ];
              execIfModified = uiInputs;
            };
            "ui:fmt" = {
              description = "Check the format of the console app.";
              exec = "pnpm format:check";
              cwd = uiDir;
              after = [ "console:install:ui" ];
            };
            "nb:code" = {
              description = "Lint the notebooks.";
              exec = "pnpm lint";
              cwd = notebooksDir;
              after = [ "console:install:nb" ];
            };
            "nb:types" = {
              description = "Check notebook types.";
              exec = "pnpm check";
              cwd = notebooksDir;
              after = [ "console:install:nb" ];
              execIfModified = notebookInputs;
            };
            "nb:fmt" = {
              description = "Check the format of the notebooks.";
              exec = "pnpm format:check";
              cwd = notebooksDir;
              after = [ "console:install:nb" ];
            };
          };
        };
      in
      {
        imports = [ ../nix/services/backend.nix ];

        packages =
          with pkgs;
          [
            console.notebooks.python
            tbls
          ]
          ++ lib.optionals stdenv.hostPlatform.isLinux [ xdg-utils ];

        languages = {
          javascript = {
            enable = true;
            pnpm.enable = true;
            lsp.enable = lib.mkDefault false;
          };
          typescript = {
            enable = true;
            lsp.enable = lib.mkDefault false;
          };
        };

        env = {
          CONSOLE_URL = data.urls.console;
          KEYCLOAK_URL = data.urls.kc;
          KEYCLOAK_USER_PASSWORD = "web-test";
          INTEGRATION_DATABASE_URL = utils.postgresUrl { database = "data_proxy"; };
          PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS = "true";
          PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD = "1";
          PLAYWRIGHT_BROWSERS_PATH = "${pkgs.playwright-driver.browsers.override {
            withChromium = false;
            withFfmpeg = false;
            withFirefox = false;
            withWebkit = false;
          }}";
        };

        inherit (checks) git-hooks;

        tasks = checks.tasks // {
          "console:push:console" = utils.mkPushTask { image = "console"; };
          "console:install:ui" = {
            description = "Install the locked dependencies of console/ui.";
            exec = "pnpm install --frozen-lockfile";
            cwd = "console/ui";
          };
          "console:install:nb" = {
            description = "Install the locked dependencies of console/notebooks.";
            exec = "pnpm install --frozen-lockfile";
            cwd = "console/notebooks";
          };
          "console:build:ui" = {
            description = "Build the console server.";
            exec = "pnpm build";
            env = consoleEnv;
            cwd = uiDir;
            after = [ "console:install:ui" ];
            before = [ (utils.processTask "console") ];
            execIfModified = uiInputs ++ [ "console/ui/static/**/*.txt" ];
          };
          "console:build:nb" = lib.mkIf (!config.devenv.isTesting) {
            description = "Build the notebook site.";
            exec = "PATH=${console.notebooks.uv}/bin:$PATH nu build.nu";
            cwd = notebooksDir;
            env = {
              OUTPUT = "site";
              PARQUET = "${console.notebooks.parquet}";
              DUCKDB_VERSION = console.notebooks.duckdbVersion;
              PLAYWRIGHT_BROWSERS_PATH = "${console.notebooks.browsers}";
            };
            after = [ "console:install:nb" ];
            before = [ (utils.processTask "nb") ];
            execIfModified = notebookInputs ++ [
              "console/notebooks/build.nu"
              "console/notebooks/notebooks/**/*.py"
            ];
          };
          "console:open:browser" = lib.mkIf (!config.devenv.isTesting) {
            description = "Open the console in the browser. Run it with `devenv tasks run console:open:browser`.";
            exec = lib.escapeShellArgs [
              (if pkgs.stdenv.hostPlatform.isDarwin then "open" else "xdg-open")
              "${urls.console}/console"
            ];
            after = [ (utils.processTask "gateway") ];
          };
          "docs:diagrams" = {
            description = "Generate the owned-table diagrams from the local databases.";
            exec = "nu --no-config-file scripts/diagrams.nu";
            env = {
              TBLS_APP_DSN = "${utils.postgresUrl { database = appDatabase; }}?sslmode=disable";
              TBLS_CATALOG_DSN = "${utils.postgresUrl { database = catalogDatabase; }}?sslmode=disable";
            };
            cwd = config.devenv.root;
          };
        };

        processes = {
          console =
            utils.mkProcess {
              command = [
                "node"
                "build"
              ];
              env = consoleEnv;
            }
            // {
              cwd = uiDir;
              ports.main.allocate = 13004;
              after = map utils.processTask [
                "pg"
                "s3"
                "kc"
                "pgrest"
              ];
              ready = utils.probes.http {
                port = appPort;
                path = "/console/healthz";
              };
            };

          gateway =
            utils.mkProcess {
              command = [
                (lib.getExe pkgs.caddy)
                "reverse-proxy"
                "--from"
                ":${toString gatewayPort}"
                "--to"
                "127.0.0.1:${toString appPort}"
              ];
            }
            // {
              ports.main.allocate = 13001;
              ready = utils.probes.http {
                port = gatewayPort;
                path = "/console/healthz";
              };
              after = [ (utils.processTask "console") ];
            };

          nb = lib.mkIf (!config.devenv.isTesting) (
            utils.mkProcess {
              command = [
                "node"
                "serve.ts"
              ];
              env = {
                PORT = data.notebooksPort;
                CONSOLE_ORIGIN = urls.console;
                STORAGE_ORIGIN = urls.s3;
              };
            }
            // {
              cwd = notebooksDir;
              ready = utils.probes.http {
                port = data.notebooksPort;
                path = "/config.js";
              };
            }
          );
        };

        enterTest = ''
          pnpm --dir console/ui test
          pnpm --dir console/ui exec bddgen
          pnpm --dir console/ui exec playwright test ''${PLAYWRIGHT_ARGS:-}
        '';
      };
  };
}
