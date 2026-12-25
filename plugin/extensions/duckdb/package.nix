{
  lib,
  callPackage,
  utils,
}:
let
  mkPlugin = callPackage ../../../nix/extensions/postgres.nix { inherit utils; };
in
mkPlugin {
  name = "pg_data_proxy_duckdb";
  version = "1.0.0";
  subdir = "extensions/duckdb";
  sources = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../.clang-format
      ../../.clang-tidy
      ../../include
      ./Makefile
      ./src
      ./pg_data_proxy_duckdb.control
      ./pg_data_proxy_duckdb--1.0.0.sql
    ];
  };
}
