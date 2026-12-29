{
  lib,
  callPackage,
  inputs,
  postgresql_18,
  utils,
}:
let
  mkDuckdbExtensions = callPackage ../nix/extensions/duckdb { inherit inputs; };

  pg_duckdb = callPackage ./pg_duckdb {
    inherit inputs;
    extensions = mkDuckdbExtensions [
      "ducklake"
      "postgres_scanner"
      "bigquery"
      "datasketches"
    ];
  };

  pg_data_proxy = callPackage ../nix/lib/plugin.nix { inherit utils; } {
    name = "pg_data_proxy";
    version = "1.0.0";
    sources = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./.clang-format
        ./.clang-tidy
        ./include
        ./src
        ./Makefile
        ./pg_data_proxy.control
        ./pg_data_proxy--1.0.0.sql
      ];
    };
  };

  pg_data_proxy_extensions = lib.mapAttrs (
    name: _: callPackage ./extensions/${name}/package.nix { inherit utils; }
  ) (lib.filterAttrs (_: type: type == "directory") (builtins.readDir ./extensions));

  server = postgresql_18.withPackages (ps: [
    ps.postgis
    pg_duckdb
    pg_data_proxy
  ]);

in
{
  postgres = server.overrideAttrs (old: {
    passthru = (old.passthru or { }) // {
      inherit pg_data_proxy pg_duckdb;
    };
  });
  testPostgres = postgresql_18.withPackages (
    ps:
    [
      ps.postgis
      pg_duckdb
      pg_data_proxy.sanitized
    ]
    ++ lib.mapAttrsToList (_: extension: extension.sanitized) pg_data_proxy_extensions
  );
  inherit pg_data_proxy_extensions;
}
