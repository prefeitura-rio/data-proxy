{
  lib,
  stdenv,
  fetchPnpmDeps,
  nodejs_24,
  pnpm,
  pnpmConfigHook,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "console-ui";
  version = "1.0.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./.npmrc
      ./package.json
      ./pnpm-lock.yaml
      ./pnpm-workspace.yaml
      ./src
      ./static
      ./tsconfig.json
      ./vite.config.ts
    ];
  };

  nativeBuildInputs = [
    nodejs_24
    pnpmConfigHook
    pnpm
  ];

  pnpmDeps = fetchPnpmDeps {
    inherit (finalAttrs) pname version src;
    inherit pnpm;
    fetcherVersion = 5;
    hash = "sha256-WW+pK8TIwAYSbdzhvJSirH/dE/pBT1IGxo+k3UricdQ=";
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
})
