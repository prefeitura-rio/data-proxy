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
                description = "Check table comments of the migrated schema.";
                exec = "nu scripts/migrations.nu lint tbls";
                after = [ (utils.processTask "pg") ];
                wantedBy = [ (utils.processTask "pg") ];
                execIfModified = migrationInputs ++ [ "migrations/.tbls.yaml" ];
              };
              "db:lint:comments" = {
                description = "Check schema, function and procedure comments.";
                exec = "nu scripts/migrations.nu lint comments";
                after = [ (utils.processTask "pg") ];
                wantedBy = [ (utils.processTask "pg") ];
                execIfModified = migrationInputs;
              };
              "db:test:diff" = {
                description = "Check that migration 40 changes only comments.";
                exec = "nu scripts/migrations.nu diff --version 40 --comments-only";
                after = [ (utils.processTask "pg") ];
                wantedBy = [ (utils.processTask "pg") ];
              };
              "db:lint" = {
                description = "Run the migration checks that need no database. The checks that need PostgreSQL run in `db test`.";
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
