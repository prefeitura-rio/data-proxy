{ lib, pkgs, ... }:
{
  profiles.chart = {
    extends = [ "base" ];
    module =
      { utils, ... }:
      let
        chartFiles = [
          "helm/**/*.yaml"
          "helm/**/*.sql"
          "helm/**/*.nu"
          "helm/**/*.tpl"
          "helm/**/*.toml"
          "helm/**/*.nix"
          "helm/**/*.lock"
          "helm/**/*.json"
          "helm/**/*.conf"
        ];
      in
      {

        packages = with pkgs; [
          cocogitto
          go-containerregistry
          kubeconform
          taplo
        ];

        languages.helm = {
          enable = true;
          plugins = [ "helm-unittest" ];
          lsp.enable = lib.mkDefault false;
        };

        git-hooks.hooks = {
          chart-lint-helm = utils.mkHook {
            profile = "chart";
            task = "chart:lint:helm";
            files = "^helm/.*\\.(yaml|tpl|sql|nu|toml|json|conf)$";
          };
          chart-lint-toml = utils.mkHook {
            profile = "chart";
            task = "chart:lint:toml";
            files = "^(helm/files/config/rbac\\.(toml|schema\\.json)|\\.taplo\\.toml)$";
          };
        };

        enterTest = "nu scripts/helm.nu";

        tasks = {
          "chart:lint:helm" = {
            exec = "helm lint helm/ --strict -f helm/ci/test-values.yaml";
            description = "Lint the Helm chart.";
            execIfModified = chartFiles;
          };
          "chart:lint:toml" = {
            description = "Lint the RBAC rules file.";
            exec = ''
              taplo lint helm/files/config/rbac.toml
              taplo fmt --check helm/files/config/rbac.toml
            '';
            execIfModified = [
              "helm/files/config/rbac.toml"
              "helm/files/config/rbac.schema.json"
              ".taplo.toml"
            ];
          };
        };
      };
  };
}
