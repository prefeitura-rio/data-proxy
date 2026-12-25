{ ... }:
{
  profiles.default = {
    extends = [
      "console"
      "sync"
      "proxy"
      "plugin"
      "db"
      "provider"
      "chart"
      "docs"
      "tools"
    ];
    module =
      {
        config,
        pkgs,
        utils,
        ...
      }:
      let
        k6Dir = "${config.devenv.root}/k6";
        bin = "${config.devenv.root}/console/ui/node_modules/.bin";

        k6Checks = utils.mkChecks {
          profile = "default";
          prefix = "k6";
          files = "^k6/.*\\.(js|json)$";
          checks = {
            code = {
              description = "Lint the k6 suites.";
              exec = "${bin}/oxlint .";
              cwd = k6Dir;
              after = [ "console:install:ui" ];
            };
            fmt = {
              description = "Check the format of the k6 suites.";
              exec = "${bin}/oxfmt --check .";
              cwd = k6Dir;
              after = [ "console:install:ui" ];
            };
          };
        };
      in
      {
        imports = [ ../services/bigquery ];

        inherit (k6Checks) git-hooks tasks;

        images.k6 = pkgs.callPackage ../../k6/package.nix { inherit utils; };

        languages = {
          go = {
            enable = true;
            delve.enable = true;
            lsp = {
              enable = true;
              package = pkgs.gopls;
            };
          };
          python.lsp = {
            enable = true;
            package = pkgs.pyrefly;
          };
          javascript.lsp.enable = true;
          typescript.lsp.enable = true;
          helm.lsp.enable = true;
        };

        env = {
          KUBECONFIG = "k3d/.kubeconfig";
          ISTIO_CHARTS_DIR = "${
            pkgs.fetchzip {
              url = "https://github.com/istio/istio/releases/download/1.30.8/istio-1.30.8-linux-amd64.tar.gz";
              hash = "sha256-r2U6nyfUNRjiEek+Ihuo/+A6HULBdYjMVq4Sfiv/Kw8=";
            }
          }/manifests/charts";
        };

        packages = with pkgs; [
          kubecolor
          kubectl
          k6
          k3d
        ];

        scripts.cluster = {
          description = "Run the commands of the local cluster.";
          package = pkgs.nushell;
          binary = "nu";
          exec = ../../scripts/cluster.nu;
          packages = with pkgs; [
            go-containerregistry
            helmfile
            pkgsStatic.socat
          ];
        };
      };
  };
}
