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
          "migrations/rbac.json"
        ];

        checks = utils.mkChecks {
          profile = "db";
          files = "^migrations/.*";
          checks = {
            checksums = {
              description = "Check migration checksums and manifest coverage.";
              exec = "nu scripts/migrations.nu lint checksums";
              execIfModified = migrationInputs;
            };
            squawk = {
              description = "Lint the migrations that are new against main with squawk.";
              exec = "nu scripts/migrations.nu lint squawk";
              execIfModified = migrationInputs ++ [ "migrations/.squawk.toml" ];
            };
            rbac = {
              description = "Require a new migration that applies a changed rbac.json.";
              exec = "nu scripts/migrations.nu lint rbac";
              execIfModified = migrationInputs;
            };
          };
        };

        withPostgres =
          task:
          task
          // {
            after = [ (utils.processTask "pg") ];
            wantedBy = [ (utils.processTask "pg") ];
          };
      in
      {
        imports = [
          ../nix/python.nix
          ../nix/services/postgres.nix
        ];

        packages = with pkgs; [
          squawk
          tbls
          goose
          postgresql_18
        ];

        inherit (checks) git-hooks;

        tasks = lib.mapAttrs (_: task: task // { cwd = config.devenv.root; }) (
          checks.tasks
          // {
            "db:lint:tbls" = withPostgres {
              description = "Check table comments of the migrated schema.";
              exec = "nu scripts/migrations.nu lint tbls";
              execIfModified = migrationInputs ++ [ "migrations/.tbls.yaml" ];
            };
            "db:lint:comments" = withPostgres {
              description = "Check schema, function and procedure comments.";
              exec = "nu scripts/migrations.nu lint comments";
              execIfModified = migrationInputs;
            };
            "db:test:diff" = withPostgres {
              description = "Check that migration 40 changes only comments.";
              exec = "nu scripts/migrations.nu diff --version 40 --comments-only";
            };
          }
        );
      };
  };
}
