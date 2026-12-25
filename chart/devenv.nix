{ lib, pkgs, ... }:
{
  profiles.chart = {
    extends = [ "base" ];
    module =
      { utils, ... }:
      let
        chartScripts = lib.fileset.toSource {
          root = ../scripts;
          fileset = lib.fileset.unions [
            ../scripts/chart.nu
            ../scripts/lib.nu
          ];
        };

        chartSources = lib.cleanSourceWith {
          src = ./.;
          filter =
            path: _:
            !builtins.elem (baseNameOf path) [
              ".devenv"
              ".envrc"
              "devenv.lock"
              "devenv.nix"
              "package.nix"
            ];
        };

        checks = utils.mkChecks {
          profile = "chart";
          files = "^chart/.*\\.(yaml|tpl|sql|nu|toml|json|js|conf)$";
          checks.templates = {
            description = "Lint the chart templates and values.";
            exec = "helm lint chart/ --strict -f chart/ci/test-values.yaml";
          };
        };
      in
      {
        packages = with pkgs; [
          cocogitto
          go-containerregistry
          kubeconform
          oras
        ];

        languages.helm = {
          enable = true;
          plugins = [ "helm-unittest" ];
          lsp.enable = lib.mkDefault false;
        };

        inherit (checks) git-hooks;

        tasks = checks.tasks // {
          "chart:push:jobs" = utils.mkPushTask { image = "jobs"; };
        };

        enterTest = "nu scripts/chart.nu test";

        images.jobs = pkgs.callPackage ./package.nix { inherit utils; };

        outputs = {
          chart = pkgs.runCommand "data-proxy-chart" {
            nativeBuildInputs = with pkgs; [
              kubernetes-helm
              nushell
              oras
            ];
          } ''nu --no-config-file ${chartScripts}/chart.nu package ${chartSources} "$out" '';
        };
      };
  };
}
