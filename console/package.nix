{
  callPackage,
  linkFarm,
  nodejs-slim_24,
  nodejs_24,
  pnpm_11,
  utils,
}:
let
  pnpm = pnpm_11.override { nodejs = nodejs_24; };
  ui = callPackage ./ui/package.nix { inherit pnpm; };
  notebooks = callPackage ./notebooks/package.nix { inherit pnpm; };

  layout = linkFarm "console-layout" (
    map
      (name: {
        name = "app/${name}";
        path = "${ui}/${name}";
      })
      [
        "build"
        "node_modules"
        "package.json"
      ]
    ++ [
      {
        name = "app/notebooks";
        path = notebooks.site;
      }
    ]
  );
in
{
  inherit ui;
  inherit (notebooks)
    browsers
    duckdbVersion
    parquet
    python
    uv
    ;

  image = utils.mkImage {
    name = "data-proxy-console";
    uid = 1000;
    user = "node";
    packages = [
      nodejs-slim_24
      layout
    ];
    config = {
      WorkingDir = "/app";
      Cmd = [
        "node"
        "build"
      ];
      ExposedPorts = {
        "3000/tcp" = { };
        "8080/tcp" = { };
      };
    };
  };
}
