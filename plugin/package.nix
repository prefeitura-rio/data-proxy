{
  lib,
  callPackage,
  glibcLocales,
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

  pg_data_proxy = callPackage ../nix/extensions/postgres.nix { inherit utils; } {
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

  image = utils.mkImage {
    name = "data-proxy-postgres";
    uid = 26;
    user = "postgres";
    packages = [ server ];
    rootCommands = ''
      ${lib.concatMapStringsSep "\n" (check: "test -e ${check}") (lib.attrValues pg_data_proxy.checks)}

      mkdir -p usr/local/lib/pg_duckdb var/lib/postgresql
      ln -s ${pg_duckdb}/lib/pg_duckdb/extensions usr/local/lib/pg_duckdb/extensions
      cp -r --no-preserve=mode ${pg_duckdb}/share/pg_duckdb/home/. var/lib/postgresql/
      chown -R 26:26 var/lib/postgresql
    '';
    config.Env = [
      "PATH=/bin"
      "HOME=/var/lib/postgresql"
      "LANG=en_US.UTF-8"
      "LOCALE_ARCHIVE=${glibcLocales}/lib/locale/locale-archive"
      "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
    ];
  };
in
{
  postgres = server.overrideAttrs (old: {
    passthru = (old.passthru or { }) // {
      inherit pg_data_proxy pg_duckdb image;
    };
  });
  inherit pg_data_proxy_extensions;
}
