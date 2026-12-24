{ pkgs, ... }:
{
  profiles.default = {
    extends = [
      "console"
      "sync"
      "proxy"
      "plugin"
      "db"
      "provider"
      "k6"
      "chart"
      "docs"
      "tools"
    ];
    module = {
      imports = [ ../services/bigquery ];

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
