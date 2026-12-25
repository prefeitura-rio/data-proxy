{
  lib,
  utils,
  stdenv,
  stdenvNoCC,
  cacert,
  fetchurl,
  fetchPnpmDeps,
  linkFarm,
  nodejs-slim_24,
  nodejs_24,
  nushell,
  playwright-driver,
  pnpm_11,
  pnpmConfigHook,
  python3,
  ruff,
  writeShellScriptBin,
}:
let
  pnpm = pnpm_11.override { nodejs = nodejs_24; };

  # The DuckDB version of duckdb-wasm in console/notebooks/package.json.
  duckdbVersion = "v1.4.3";

  parquet = fetchurl {
    url = "https://extensions.duckdb.org/${duckdbVersion}/wasm_eh/parquet.duckdb_extension.wasm";
    hash = "sha256-InZcj33HQc2itXGmase7NVKV19aabDflMVsmVnKYT1U=";
  };

  withoutBuildOutput =
    src:
    lib.cleanSourceWith {
      inherit src;
      filter =
        path: _:
        !builtins.elem (baseNameOf path) [
          ".features-gen"
          ".svelte-kit"
          "build"
          "dist"
          "node_modules"
          "site"
          "test-results"
          "tests"
        ];
    };

  ui = stdenv.mkDerivation (finalAttrs: {
    pname = "console-ui";
    version = "1.0.0";
    src = withoutBuildOutput ./ui;

    nativeBuildInputs = [
      nodejs_24
      pnpmConfigHook
      pnpm
    ];

    pnpmDeps = fetchPnpmDeps {
      inherit (finalAttrs) pname version src;
      inherit pnpm;
      fetcherVersion = 5;
      hash = "sha256-Vr0p1TLh7Pocnbb6xTCairE/nlk1913QXLkZ5FiYX/M=";
    };

    env = {
      OIDC_ISSUER = "build";
      OIDC_CLIENT_ID = "build";
      OIDC_CLIENT_SECRET = "build";
      COOKIE_SECRET = "build";
      POSTGREST_URL = "http://build";
      ORIGIN = "http://build";
    };

    buildPhase = ''
      runHook preBuild
      pnpm build
      CI=true pnpm prune --prod
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -r build node_modules package.json $out/
      runHook postInstall
    '';
  });

  python =
    (python3.override {
      packageOverrides =
        _: super:
        lib.genAttrs [
          "httpcore2"
          "httpx2"
          "narwhals"
          "starlette"
        ] (name: super.${name}.overridePythonAttrs { doCheck = false; });
    }).withPackages
      (ps: [
        ps.marimo
        ps.playwright
        ps.polars
      ]);

  browsers = playwright-driver.browsers;

  # marimo runs `uv tool run ruff` to find the local imports of a notebook. The PyPI binary of ruff does not start
  # in the sandbox, so this uv runs the ruff of Nixpkgs with the arguments that follow the command name.
  uv = writeShellScriptBin "uv" ''
    while [ "$#" -gt 0 ] && [ "$1" != ruff ]; do shift; done
    shift
    exec ${lib.getExe ruff} "$@"
  '';

  notebookExport = stdenvNoCC.mkDerivation {
    name = "console-notebook-export";
    src = lib.fileset.toSource {
      root = ./notebooks;
      fileset = ./notebooks/notebooks;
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
      SSL_CERT_FILE = "${cacert}/etc/ssl/certs/ca-bundle.crt";
      NIX_SSL_CERT_FILE = "${cacert}/etc/ssl/certs/ca-bundle.crt";
      PLAYWRIGHT_BROWSERS_PATH = browsers;
      PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS = "true";
    };

    buildPhase = ''
      export HOME=$TMPDIR
      marimo export html-wasm notebooks/query.py --output $out --mode edit --offline --force --no-sandbox
    '';
  };

  notebooks = stdenv.mkDerivation (finalAttrs: {
    pname = "console-notebooks";
    version = "0.0.1";
    src = withoutBuildOutput ./notebooks;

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
      OUTPUT=site EXPORTED=${notebookExport} PARQUET=${parquet} DUCKDB_VERSION=${duckdbVersion} \
        nu --no-config-file build.nu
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

  layout = linkFarm "console-layout" [
    {
      name = "app/build";
      path = "${ui}/build";
    }
    {
      name = "app/node_modules";
      path = "${ui}/node_modules";
    }
    {
      name = "app/package.json";
      path = "${ui}/package.json";
    }
    {
      name = "app/notebooks";
      path = notebooks;
    }
  ];
in
{
  inherit
    browsers
    duckdbVersion
    notebookExport
    notebooks
    parquet
    python
    ui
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
