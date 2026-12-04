{ ... }:
{
  profiles.console = {
    extends = [ "backend" ];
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
        appPort = data.port "console" "main";
        gatewayPort = data.port "gateway" "main";
        catalogDatabase = data.databases.catalog;
        s3Bucket = data.bucket;
        appDatabase = data.databases.app;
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
          S3_BUCKET = s3Bucket;
          S3_ENDPOINT = urls.s3;
          S3_REGION = "us-east-1";
          S3_SECRET_KEY = storage.reader.secretKey;
          CATALOG_URL = utils.postgresUrl {
            database = catalogDatabase;
            user = postgres.roles.signer;
            password = postgres.passwords.signer;
          };
        };

        notebookInputs = [
          "console/notebooks/*.ts"
          "console/notebooks/tsconfig.json"
          "console/notebooks/package.json"
          "console/notebooks/pnpm-lock.yaml"
          "console/notebooks/pnpm-workspace.yaml"
          "console/notebooks/.oxlintrc.json"
          "console/notebooks/.oxfmtrc.json"
          "console/notebooks/src/**/*.css"
          "console/notebooks/src/**/*.ts"
        ];

        consoleInputs = [
          "console/ui/package.json"
          "console/ui/pnpm-lock.yaml"
          "console/ui/tsconfig.json"
          "console/ui/vite.config.ts"
          "console/ui/playwright.config.ts"
          "console/ui/eslint.config.js"
          "console/ui/.oxlintrc.json"
          "console/ui/.oxfmtrc.json"
          "console/ui/.npmrc"
          "console/ui/src/**/*.ts"
          "console/ui/src/**/*.svelte"
          "console/ui/src/**/*.svg"
          "console/ui/src/**/*.html"
          "console/ui/src/**/*.css"
          "console/ui/tests/**/*.ts"
          "console/ui/tests/**/*.feature"
        ];
      in
      {
        key = "data-proxy-console";
        tasks."devenv:git-hooks:run".exec = lib.mkForce null;

        packages =
          with pkgs;
          [
            tbls
          ]
          ++ lib.optionals stdenv.hostPlatform.isLinux [ xdg-utils ];
        imports = [
          {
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

            git-hooks.hooks = {
              console-lint-ui = utils.mkHook {
                profile = "console";
                task = "console:lint:ui";
                files = "^console/ui/.*\\.(ts|js|mjs|svelte|json)$";
              };
              console-lint-fmt = utils.mkHook {
                profile = "console";
                task = "console:lint:fmt";
                files = "^console/ui/.*\\.(ts|js|mjs|svelte|css|json|md)$";
              };
              nb-lint-ts = utils.mkHook {
                profile = "console";
                task = "nb:lint:ts";
                files = "^console/notebooks/.*\\.(ts|js|mjs|json)$";
              };
              nb-lint-fmt = utils.mkHook {
                profile = "console";
                task = "nb:lint:fmt";
                files = "^console/notebooks/.*\\.(ts|js|mjs|css|json|md)$";
              };
            };

            tasks = {
              "console:install:ui" = {
                exec = "pnpm install --frozen-lockfile";
                description = "Install the locked dependencies of console/ui.";
                cwd = "console/ui";
              };
              "nb:install:deps" = {
                exec = "pnpm install --frozen-lockfile";
                description = "Install the locked dependencies of console/notebooks.";
                cwd = "console/notebooks";
              };
              "console:lint:ui" = {
                description = "Run console lint and type checks in parallel.";
                before = [ "devenv:enterTest" ];
                after = [
                  "console:lint:code"
                  "console:lint:types"
                ];
              };
              "console:lint:code" = {
                description = "Lint the console app.";
                cwd = "console/ui";
                after = [ "console:install:ui" ];
                exec = "pnpm lint";
                execIfModified = consoleInputs;
              };
              "console:lint:types" = {
                description = "Check console types.";
                cwd = "console/ui";
                after = [ "console:install:ui" ];
                exec = "pnpm check";
                execIfModified = consoleInputs;
              };
              "console:lint:fmt" = {
                description = "Check the format of the console app.";
                cwd = "console/ui";
                after = [ "console:install:ui" ];
                before = [ "devenv:enterTest" ];
                exec = "pnpm format:check";
                execIfModified = consoleInputs;
              };
              "nb:lint:ts" = {
                description = "Run notebook lint and type checks in parallel.";
                before = [ "devenv:enterTest" ];
                after = [
                  "nb:lint:code"
                  "nb:lint:types"
                ];
              };
              "nb:lint:code" = {
                description = "Lint the notebooks.";
                cwd = "console/notebooks";
                after = [ "nb:install:deps" ];
                exec = "pnpm lint";
                execIfModified = notebookInputs;
              };
              "nb:lint:types" = {
                description = "Check notebook types.";
                cwd = "console/notebooks";
                after = [ "nb:install:deps" ];
                exec = "pnpm check";
                execIfModified = notebookInputs;
              };
              "nb:lint:fmt" = {
                description = "Check the format of the notebooks.";
                cwd = "console/notebooks";
                after = [ "nb:install:deps" ];
                before = [ "devenv:enterTest" ];
                exec = "pnpm format:check";
                execIfModified = notebookInputs;
              };
            };
          }
          {
            tasks = {
              "console:build:ui" = {
                exec = "pnpm build";
                env = consoleEnv;
                description = "Build the console server.";
                cwd = "${config.devenv.root}/console/ui";
                after = [ "console:install:ui" ];
                before = [ (utils.processTask "console") ];
                execIfModified = [
                  "console/ui/package.json"
                  "console/ui/pnpm-lock.yaml"
                  "console/ui/.npmrc"
                  "console/ui/tsconfig.json"
                  "console/ui/vite.config.ts"
                  "console/ui/src/**/*.ts"
                  "console/ui/src/**/*.svelte"
                  "console/ui/src/**/*.svg"
                  "console/ui/src/**/*.html"
                  "console/ui/src/**/*.css"
                  "console/ui/static/**/*.txt"
                ];
              };
              "docs:diagrams" = {
                exec = "nu --no-config-file scripts/diagrams.nu";
                env = {
                  TBLS_APP_DSN = "${utils.postgresUrl { database = appDatabase; }}?sslmode=disable";
                  TBLS_CATALOG_DSN = "${utils.postgresUrl { database = catalogDatabase; }}?sslmode=disable";
                };
                description = "Generate the owned-table diagrams from the local databases.";
                cwd = config.devenv.root;
              };
              "console:open:browser" = lib.mkIf (!config.devenv.isTesting) ({
                exec = lib.escapeShellArgs [
                  (if pkgs.stdenv.hostPlatform.isDarwin then "open" else "xdg-open")
                  "${urls.console}/console"
                ];
                description = "Open the console in the browser. Run it with `devenv tasks run console:open:browser`.";
                after = [ (utils.processTask "gateway") ];
              });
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
                  cwd = "${config.devenv.root}/console/ui";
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
            };
          }
          {
            tasks = lib.mkIf (!config.devenv.isTesting) {
              "nb:build:site" = {
                exec = "nu build.nu notebooks/query.py site";
                description = "Build the notebook site.";
                cwd = "${config.devenv.root}/console/notebooks";
                before = [ (utils.processTask "nb") ];
                execIfModified = [
                  "console/notebooks/build.nu"
                  "console/notebooks/bundle.ts"
                  "console/notebooks/tsconfig.json"
                  "console/notebooks/package.json"
                  "console/notebooks/pnpm-lock.yaml"
                  "console/notebooks/pnpm-workspace.yaml"
                  "console/notebooks/pyproject.toml"
                  "console/notebooks/uv.lock"
                  "console/notebooks/src/**/*.css"
                  "console/notebooks/src/**/*.ts"
                  "console/notebooks/notebooks/**/*.py"
                ];
              };
            };

            processes = lib.mkIf (!config.devenv.isTesting) {
              nb =
                utils.mkProcess {
                  command = [
                    "node"
                    "server.ts"
                  ];
                  env = {
                    PORT = data.notebooksPort;
                    CONSOLE_ORIGIN = urls.console;
                    STORAGE_ORIGIN = urls.s3;
                  };
                }
                // {
                  cwd = "${config.devenv.root}/console/notebooks";
                  ready = utils.probes.http {
                    port = data.notebooksPort;
                    path = "/config.js";
                  };
                };
            };
          }
          {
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

            enterTest = ''
              pnpm --dir console/notebooks test
              pnpm --dir console/ui test
              pnpm --dir console/ui exec bddgen
                pnpm --dir console/ui exec playwright test ''${PLAYWRIGHT_ARGS:-}
            '';
          }
        ];
      };
  };

}
