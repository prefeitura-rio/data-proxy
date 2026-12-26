{
  lib,
  utils,
  buildGoModule,
  k6,
  linkFarm,
}:
let
  sources = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.difference ./. (
      lib.fileset.unions [
        ./package.nix
        ./runner
      ]
    );
  };

  binary = buildGoModule {
    pname = "k6-with-extensions";
    inherit (k6) version;
    src = lib.fileset.toSource {
      root = ./runner;
      fileset = ./runner;
    };
    vendorHash = "sha256-RWX8+XoMz5/4MbUSWPESZaDfT6dpRkBzdxP3/KXs7tU=";
    env.CGO_ENABLED = "0";
  };

  scripts = linkFarm "k6-scripts" (
    lib.mapAttrsToList (name: _: {
      name = "scripts/${name}";
      path = "${sources}/${name}";
    }) (builtins.readDir sources)
    ++ [
      {
        name = "scripts/rbac.json";
        path = ../migrations/rbac.json;
      }
    ]
  );
in
utils.mkImage {
  name = "k6";
  uid = 10001;
  user = "k6";
  packages = [
    binary
    scripts
  ];
  config = {
    WorkingDir = "/scripts";
    Entrypoint = [
      "k6"
      "run"
    ];
  };
}
