{ lib, pkgs, ... }:
let
  containerfiles = builtins.attrNames (
    lib.filterAttrs (name: _: lib.hasPrefix "Containerfile." name) (builtins.readDir ../..)
  );
in
{
  profiles.tools = {
    extends = [ "base" ];
    module =
      { utils, ... }:
      {
        packages = with pkgs; [
          actionlint
          cocogitto
          diffutils
          hadolint
          nu-lint
          shellcheck
        ];

        git-hooks.hooks = {
          ripsecrets.enable = true;
          tools-lint = utils.mkHook {
            profile = "tools";
            task = "tools:lint";
            files = "^(\\.github/.*\\.ya?ml|.*\\.(go|js|lua|nix|nu|py|sql|svelte|toml|tpl|ts)|Containerfile\\..*|migrations/SHA256SUMS|README\\.md|AGENTS\\.md|STYLEGUIDE\\.md)$";
          };
        };

        tasks = {
          "tools:lint:migrations" = {
            description = "Check migration checksums and manifest coverage.";
            exec = ''
              sha256sum --check --strict migrations/SHA256SUMS
              expected=$(sort migrations/SHA256SUMS)
              actual=$(sha256sum migrations/*/*.sql)
              actual=$(sort <<< "$actual")
              diff --unified <(printf '%s\n' "$expected") <(printf '%s\n' "$actual")
            '';
            execIfModified = [
              "migrations/*/*.sql"
              "migrations/SHA256SUMS"
            ];
          };
          "tools:lint:commits" = {
            description = "Check recent commit syntax with Cocogitto.";
            exec = ''
              revisions=$(git rev-list --max-count=50 HEAD)
              readarray -t commits <<< "$revisions"
              range=()

              if [ "''${#commits[@]}" -eq 50 ]; then
                range=("''${commits[49]}..HEAD")
              fi

              cog check --ignore-merge-commits "''${range[@]}"
            '';
          };
          "tools:lint" = {
            description = "Run every tools lint task.";
            after = [
              "tools:lint:wf"
              "tools:lint:nu"
              "tools:lint:ctr"
              "tools:lint:migrations"
              "tools:lint:commits"
            ];
          };
          "tools:lint:wf" = {
            description = "Lint the GitHub workflows.";
            exec = "actionlint .github/workflows/*.yaml";
            execIfModified = [
              ".github/workflows/**/*.yaml"
              ".github/workflows/**/*.nu"
              ".github/actions/**/*.yaml"
            ];
          };
          "tools:lint:nu" = {
            exec = "nu-lint --format compact --config .nu-lint.toml .github/workflows/scripts helm/files scripts k3d/manifests/files console/notebooks";
            description = "Lint the Nushell scripts.";
            execIfModified = [
              ".github/workflows/scripts/**/*.nu"
              "helm/files/**/*.nu"
              "k3d/manifests/files/**/*.nu"
              "console/notebooks/**/*.nu"
              "scripts/**/*.nu"
              ".nu-lint.toml"
            ];
          };
          "tools:lint:ctr" = {
            description = "Lint the Containerfiles.";
            exec = ''
              ${lib.concatMapStringsSep "\n" (name: "hadolint ${name}") containerfiles}
            '';
            execIfModified = [ ".hadolint.yaml" ] ++ containerfiles;
          };
        };

      };
  };
}
