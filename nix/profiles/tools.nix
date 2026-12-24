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
      { config, utils, ... }:
      let
        checks = utils.mkChecks {
          profile = "tools";
          files = "^(\\.github/.*\\.ya?ml|.*\\.(go|js|lua|nix|nu|py|sql|svelte|toml|tpl|ts)|Containerfile\\..*|README\\.md|AGENTS\\.md|STYLEGUIDE\\.md)$";
          checks = {
            commits = {
              description = "Check recent commit syntax with Cocogitto.";
              exec = lib.getExe (
                pkgs.writeShellApplication {
                  name = "tools-lint-commits";
                  runtimeInputs = with pkgs; [
                    git
                    cocogitto
                  ];
                  text = ''
                    revisions=$(git rev-list --max-count=50 HEAD)
                    readarray -t commits <<< "$revisions"
                    range=()

                    if [ "''${#commits[@]}" -eq 50 ]; then
                      range=("''${commits[49]}..HEAD")
                    fi

                    cog check --ignore-merge-commits "''${range[@]}"
                  '';
                }
              );
            };
            wf = {
              description = "Lint the GitHub workflows.";
              exec = "actionlint .github/workflows/*.yaml";
              execIfModified = [
                ".github/workflows/**/*.yaml"
                ".github/workflows/**/*.nu"
                ".github/actions/**/*.yaml"
              ];
            };
            nu = {
              description = "Lint the Nushell scripts.";
              exec = "nu-lint --format compact --config .nu-lint.toml .github/workflows/scripts chart/files scripts k3d/manifests/files console/notebooks";
              execIfModified = [
                ".github/workflows/scripts/**/*.nu"
                "chart/files/**/*.nu"
                "k3d/manifests/files/**/*.nu"
                "console/notebooks/**/*.nu"
                "scripts/**/*.nu"
                ".nu-lint.toml"
              ];
            };
            ctr = {
              description = "Lint the Containerfiles.";
              exec = lib.concatMapStringsSep "\n" (name: "hadolint ${name}") containerfiles;
              execIfModified = [ ".hadolint.yaml" ] ++ containerfiles;
            };
          };
        };
      in
      {
        packages = with pkgs; [
          actionlint
          cocogitto
          diffutils
          hadolint
          nu-lint
          shellcheck
        ];

        git-hooks.hooks = checks.git-hooks.hooks // {
          ripsecrets.enable = true;
        };

        tasks = checks.tasks // {
          "tools:lint:secrets" = {
            description = "Run the secret-scanning hook before tests.";
            exec = "${lib.getExe config.git-hooks.package} run ripsecrets --all-files";
            after = [ "devenv:git-hooks:install" ];
            before = [ "devenv:enterTest" ];
          };
        };
      };
  };
}
