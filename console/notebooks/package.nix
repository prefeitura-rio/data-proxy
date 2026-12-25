{
  lib,
  stdenv,
  stdenvNoCC,
  cacert,
  fetchPnpmDeps,
  fetchurl,
  nodejs_24,
  nushell,
  playwright-driver,
  pnpm,
  pnpmConfigHook,
  python3,
  ruff,
  writeShellApplication,
}:
let
  certificates = "${cacert}/etc/ssl/certs/ca-bundle.crt";
  browsers = playwright-driver.browsers;

  duckdbVersion = "v1.4.3";

  parquet = fetchurl {
    url = "https://extensions.duckdb.org/${duckdbVersion}/wasm_eh/parquet.duckdb_extension.wasm";
    hash = "sha256-InZcj33HQc2itXGmase7NVKV19aabDflMVsmVnKYT1U=";
  };

  python =
    (python3.override {
      packageOverrides =
        _: super:
        lib.genAttrs [
          "httpcore2"
          "narwhals"
        ] (name: super.${name}.overridePythonAttrs { doCheck = false; });
    }).withPackages
      (ps: [
        ps.marimo
        ps.playwright
        ps.polars
      ]);

  uv = writeShellApplication {
    name = "uv";
    runtimeInputs = [ ruff ];
    text = ''
      while [ "$#" -gt 0 ] && [ "$1" != ruff ]; do shift; done
      shift
      exec ruff "$@"
    '';
  };

  export = stdenvNoCC.mkDerivation {
    name = "console-notebook-export";

    src = lib.fileset.toSource {
      root = ./.;
      fileset = ./notebooks;
    };

    nativeBuildInputs = [
      python
      uv
    ];

    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = "sha256-8oQ7r5uHXDXUqf9HQkPksBWsAvy6RTkYhxmC/D6N3oc=";

    dontConfigure = true;
    dontInstall = true;
    dontFixup = true;

    env = {
      SSL_CERT_FILE = certificates;
      NIX_SSL_CERT_FILE = certificates;
      PLAYWRIGHT_BROWSERS_PATH = browsers;
      PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS = "true";
    };

    buildPhase = ''
      export HOME=$TMPDIR
      marimo export html-wasm notebooks/query.py --output $out --mode edit --offline --force --no-sandbox
    '';
  };

  site = stdenv.mkDerivation (finalAttrs: {
    pname = "console-notebooks";
    version = "0.0.1";

    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./.npmrc
        ./build.nu
        ./package.json
        ./pnpm-lock.yaml
        ./pnpm-workspace.yaml
        ./serve.ts
        ./src
        ./tsconfig.json
      ];
    };

    nativeBuildInputs = [
      nodejs_24
      nushell
      pnpmConfigHook
      pnpm
    ];

    pnpmDeps = fetchPnpmDeps {
      inherit (finalAttrs) pname version src;
      inherit pnpm;
      fetcherVersion = 5;
      hash = "sha256-PTGtniGUMsenKbx/3GOxc30gs/v7INVb0AnXjNZYk38=";
    };

    buildPhase = ''
      runHook preBuild
      OUTPUT=site EXPORTED=${export} PARQUET=${parquet} DUCKDB_VERSION=${duckdbVersion} nu --no-config-file build.nu
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -r site $out/site
      cp serve.ts $out/
      runHook postInstall
    '';
  });
in
{
  inherit
    browsers
    duckdbVersion
    export
    parquet
    python
    site
    uv
    ;
}
