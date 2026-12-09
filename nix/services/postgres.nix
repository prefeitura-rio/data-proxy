{
  inputs,
  pkgs,
  data,
  utils,
  ...
}:
let
  inherit (data.credentials) postgres;
  container = utils.container "pg";
  containerfile = ../../Containerfile.postgres;
  # The plugin that Nix builds from the branch. The test image installs it and skips the release download.
  plugin = (
    inputs.nixpkgs-stable.legacyPackages.${pkgs.stdenv.hostPlatform.system}.callPackage
      ../../plugin/package.nix
      { }
  );
  context = pkgs.runCommand "postgres-image-context" { } ''
    mkdir -p "$out"
    cp ${containerfile} "$out/Containerfile.postgres"
  '';
  image = "localhost/data-proxy-test-pg:${
    builtins.substring 0 12 (
      builtins.hashString "sha256" (toString [
        context
        plugin
      ])
    )
  }";
  port = toString (data.port "pg" "main");
in
{
  packages = with pkgs; [
    goose
    minijinja
    postgresql_18.out
  ];

  env = {
    TEST_POSTGRES_PORT = port;
    TEST_POSTGRES_CONTAINER = container;
    TEST_POSTGRES_IMAGE = image;
  };

  tasks."pg:build:image" = {
    description = "Build the content-tagged PostgreSQL test image when it is absent.";
    before = [ (utils.processTask "pg") ];
    status = "podman image exists ${image}";
    exec = "podman build --build-context plugin-local=${plugin} --file ${context}/Containerfile.postgres --tag ${image} ${context}";
  };

  processes.pg =
    utils.mkProcess {
      command = utils.podmanRun {
        name = container;
        inherit image;
        env = {
          POSTGRES_USER = postgres.user;
          POSTGRES_PASSWORD = postgres.password;
          POSTGRES_DB = "test";
        };
        args = [
          "--user"
          "root"
        ];
        command = [
          "postgres"
          "-p"
          port
          "-c"
          "shared_preload_libraries=pg_duckdb"
          "-c"
          "duckdb.extension_directory=/usr/local/lib/pg_duckdb/extensions"
          "-c"
          "duckdb.allow_unsigned_extensions=on"
          "-c"
          "duckdb.allow_community_extensions=on"
          "-c"
          "duckdb.unsafe_allow_execution_inside_functions=on"
        ];
      };
    }
    // {
      ports.main.allocate = 15432;
      ready = utils.probes.command [
        "podman"
        "exec"
        container
        "pg_isready"
        "-p"
        port
        "-U"
        postgres.user
      ];
    };
}
