{ lib, callPackage }:
let
  mkPlugin = callPackage ../nix/plugins.nix { };
in
mkPlugin {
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
}
