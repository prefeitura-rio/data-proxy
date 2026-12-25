{
  lib,
  callPackage,
  goose,
  inputs,
  python314,
  utils,
}:
let
  workspace = inputs.uv2nix.lib.workspace.loadWorkspace {
    workspaceRoot = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./pyproject.toml
        ./uv.lock
        ./src
      ];
    };
  };

  pythonSet =
    (callPackage inputs.pyproject-nix.build.packages { python = python314; }).overrideScope
      (
        lib.composeManyExtensions [
          inputs.pyproject-build-systems.overlays.wheel
          (workspace.mkPyprojectOverlay { sourcePreference = "wheel"; })
        ]
      );

  venv = pythonSet.mkVirtualEnv "sync-venv" workspace.deps.default;

  extensions = callPackage ../nix/extensions/duckdb { inherit inputs; } [
    "httpfs"
    "ducklake"
    "postgres_scanner"
    "bigquery"
  ];

  migrations = lib.fileset.toSource {
    root = ../migrations;
    fileset = lib.fileset.fileFilter (
      file: file.hasExt "sql" || file.name == "rbac.json"
    ) ../migrations;
  };
in
{
  inherit venv;

  image = utils.mkImage {
    name = "data-proxy-sync";
    uid = 10001;
    user = "appuser";
    packages = [ goose ];
    rootCommands = ''
      mkdir -p app home/appuser/.duckdb
      cp -r --no-preserve=mode ${extensions}/extensions home/appuser/.duckdb/extensions
      cp -r --no-preserve=mode ${migrations} app/migrations
      chown -R 10001:10001 app home/appuser
    '';
    config = {
      WorkingDir = "/app";
      Env = [
        "PATH=${venv}/bin:/bin"
        "HOME=/home/appuser"
        "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
      ];
    };
  };
}
