{ ... }:
{
  profiles.db = {
    extends = [ "base" ];
    module =
      {
        config,
        lib,
        pkgs,
        utils,
        ...
      }:
      let
        migrationInputs = [
          "migrations/*/*.sql"
          "migrations/SHA256SUMS"
        ];
      in
      {
        key = "data-proxy-db";
        imports = [ ../nix/services/postgres.nix ];

        packages = with pkgs; [
          squawk
          tbls
          goose
          postgresql_18
        ];

        git-hooks.hooks.db-lint = utils.mkHook {
          profile = "db";
          task = "db:lint";
          files = "^migrations/.*";
        };

        enterTest = ''
          nu scripts/migrations.nu lint tbls
          nu scripts/migrations.nu lint comments
          nu scripts/migrations.nu diff --version 40 --comments-only
        '';

        tasks =
          lib.mapAttrs
            (
              _: task:
              task
              // {
                cwd = config.devenv.root;
              }
            )
            {
              "db:lint:checksums" = {
                description = "Check migration checksums and manifest coverage.";
                exec = "nu scripts/migrations.nu lint checksums";
                execIfModified = migrationInputs;
              };
              "db:lint:squawk" = {
                description = "Lint the migrations that are new against main with squawk.";
                exec = "nu scripts/migrations.nu lint squawk";
                execIfModified = migrationInputs ++ [ "migrations/.squawk.toml" ];
              };
              "db:lint:tbls" = {
                description = "Check table comments of the migrated schema. Needs `devenv --profile db up`.";
                exec = "nu scripts/migrations.nu lint tbls";
                execIfModified = migrationInputs ++ [ "migrations/.tbls.yml" ];
              };
              "db:lint:comments" = {
                description = "Check schema, function and procedure comments. Needs `devenv --profile db up`.";
                exec = "nu scripts/migrations.nu lint comments";
                execIfModified = migrationInputs;
              };
              "db:diff" = {
                description = "Print what the latest migration changes. Needs `devenv --profile db up`.";
                exec = "nu scripts/migrations.nu diff";
              };
              "db:lint" = {
                description = "Run the migration lint tasks that need no database.";
                before = [ "devenv:enterTest" ];
                after = [
                  "db:lint:checksums"
                  "db:lint:squawk"
                ];
              };
            };
      };
  };
}
