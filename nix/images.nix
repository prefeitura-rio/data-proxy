{
  lib,
  pkgs,
  inputs,
  plugin,
}:
let
  inherit (plugin) postgres;
  inherit (postgres) pg_data_proxy pg_duckdb;
  mkImage = pkgs.callPackage ./lib/image.nix { };
  console = pkgs.callPackage ../console/package.nix { };
  k6 = pkgs.callPackage ../k6/package.nix { };
  proxy = pkgs.callPackage ../proxy/package.nix { tableshapeSource = inputs.tableshape; };
  sync = pkgs.callPackage ../sync/package.nix { inherit inputs; };
  nginxConf = "/usr/local/openresty/nginx/conf/nginx.conf";
  migrations = lib.fileset.toSource {
    root = ../migrations;
    fileset = lib.fileset.fileFilter (
      file: file.hasExt "sql" || file.name == "rbac.json"
    ) ../migrations;
  };

  consoleLayout = pkgs.linkFarm "console-layout" (
    map
      (name: {
        name = "app/${name}";
        path = "${console.ui}/${name}";
      })
      [
        "build"
        "node_modules"
        "package.json"
      ]
    ++ [
      {
        name = "app/notebooks";
        path = console.notebooks;
      }
    ]
  );
in
{
  postgres = mkImage {
    name = "data-proxy-postgres";
    uid = 26;
    user = "postgres";
    packages = [ postgres ];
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
      "LOCALE_ARCHIVE=${pkgs.glibcLocales}/lib/locale/locale-archive"
      "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
    ];
  };

  proxy = mkImage {
    name = "data-proxy-proxy";
    uid = 10001;
    user = "proxy";
    packages = [
      pkgs.openresty
      proxy.layout
    ];
    rootCommands = ''
      mkdir -p ${dirOf (lib.removePrefix "/" nginxConf)}
      touch ${lib.removePrefix "/" nginxConf}
    '';
    config = {
      Cmd = [
        "openresty"
        "-e"
        "/dev/stderr"
        "-p"
        "/tmp/"
        "-c"
        nginxConf
        "-g"
        "daemon off;"
      ];
      ExposedPorts."8080/tcp" = { };
    };
  };

  jobs = mkImage {
    name = "data-proxy-jobs";
    uid = 1000;
    user = "nushell";
    packages = with pkgs; [
      curl
      kubectl
      minijinja
      nushell
      postgresql_18
      rclone
    ];
  };

  console = mkImage {
    name = "data-proxy-console";
    uid = 1000;
    user = "node";
    packages = [
      pkgs.nodejs-slim_24
      consoleLayout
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

  sync = mkImage {
    name = "data-proxy-sync";
    uid = 10001;
    user = "appuser";
    packages = [ pkgs.goose ];
    rootCommands = ''
      mkdir -p app home/appuser/.duckdb
      cp -r --no-preserve=mode ${sync.extensions}/extensions home/appuser/.duckdb/extensions
      cp -r --no-preserve=mode ${migrations} app/migrations
      chown -R 10001:10001 app home/appuser
    '';
    config = {
      WorkingDir = "/app";
      Env = [
        "PATH=${sync.venv}/bin:/bin"
        "HOME=/home/appuser"
        "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
      ];
    };
  };

  k6 = mkImage {
    name = "k6";
    uid = 10001;
    user = "k6";
    packages = [
      k6.binary
      k6.scripts
    ];
    config = {
      WorkingDir = "/scripts";
      Entrypoint = [
        "k6"
        "run"
      ];
    };
  };
}
// lib.mapAttrs' (
  name: package:
  lib.nameValuePair "pg_data_proxy_${name}" (mkImage {
    name = "pg_data_proxy_${name}";
    uid = 26;
    user = "postgres";
    rootCommands = ''
      ${lib.concatMapStringsSep "\n" (check: "test -e ${check}") (lib.attrValues package.checks)}

      mkdir -p lib share/extension

      cp -rL ${package}/lib/. lib/
      cp -rL ${package}/share/postgresql/extension/. share/extension/

      if [ -d ${package}/include ]; then
        cp -rL ${package}/include include
      fi

      chmod -R u+w .
    '';
  })
) plugin.pg_data_proxy_extensions
