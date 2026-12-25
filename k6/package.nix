{
  lib,
  utils,
  stdenvNoCC,
  xk6,
  go,
  git,
  nukeReferences,
  cacert,
  k6,
  linkFarm,
}:
let
  extensions = [ "github.com/grafana/xk6-kubernetes@v0.12.0" ];
  withFlags = lib.concatMapStringsSep " " (extension: "--with ${extension}") extensions;

  sources = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.difference ./. ./package.nix;
  };

  binary = stdenvNoCC.mkDerivation {
    name = "k6-with-extensions";
    dontFixup = true;
    dontUnpack = true;
    outputHash = "sha256-IdzysVzIcMb/OqHEkfaF8QQEYyRMfBvEDQbTUxyri2c=";
    outputHashAlgo = "sha256";
    outputHashMode = "recursive";

    nativeBuildInputs = [
      xk6
      go
      git
      nukeReferences
    ];

    SSL_CERT_FILE = "${cacert}/etc/ssl/certs/ca-bundle.crt";
    GOTOOLCHAIN = "local";
    GOFLAGS = "-trimpath";
    CGO_ENABLED = "0";

    buildPhase = ''
      export HOME="$TMPDIR" GOPATH="$TMPDIR/go" GOCACHE="$TMPDIR/cache"
      xk6 build v${k6.version} ${withFlags} --output k6
    '';

    installPhase = ''
      install -D k6 "$out/bin/k6"
      nuke-refs "$out/bin/k6"
    '';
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
