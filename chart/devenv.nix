{ lib, pkgs, ... }:
{
  profiles.chart = {
    extends = [ "base" ];
    module =
      { utils, ... }:
      let
        chartFiles = [
          "chart/**/*.yaml"
          "chart/**/*.sql"
          "chart/**/*.nu"
          "chart/**/*.tpl"
          "chart/**/*.toml"
          "chart/**/*.nix"
          "chart/**/*.lock"
          "chart/**/*.json"
          "chart/**/*.js"
          "chart/**/*.conf"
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

        git-hooks.hooks.chart-lint = utils.mkHook {
          profile = "chart";
          task = "chart:lint";
          files = "^(chart/.*\\.(yaml|tpl|sql|nu|toml|json|js|conf)$|\\.taplo\\.toml$)";
        };

        enterTest = "nu scripts/chart.nu";

        tasks = {
          "devenv:git-hooks:run".exec = lib.mkForce null;
          "chart:lint" = {
            description = "Run the chart checks in parallel.";
            before = [ "devenv:enterTest" ];
            after = [
              "chart:lint:templates"
              "chart:lint:toml"
            ];
          };
          "chart:lint:templates" = {
            exec = "helm lint chart/ --strict -f chart/ci/test-values.yaml";
            description = "Lint the chart templates and values.";
            execIfModified = chartFiles;
          };
          "chart:lint:toml" = {
            description = "Lint the RBAC rules file.";
            exec = ''
              taplo lint chart/files/config/rbac.toml
              taplo fmt --check chart/files/config/rbac.toml
            '';
            execIfModified = [
              "chart/files/config/rbac.toml"
              "chart/files/config/rbac.schema.json"
              ".taplo.toml"
            ];
          };
        };
      };
  };
}
