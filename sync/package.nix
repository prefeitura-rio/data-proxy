{
  lib,
  callPackage,
  inputs,
  python314,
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
in
{
  inherit venv extensions;
}
