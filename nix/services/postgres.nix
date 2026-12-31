{
  lib,
  pkgs,
  data,
  utils,
  plugin,
  ...
}:
let
  inherit (data.credentials) postgres;
  quote = lib.escapeShellArg;

  inherit (plugin.postgres) pg_duckdb;
  server = plugin.testPostgres;

  port = toString (data.port "pg" "main");
  dataDir = utils.stateFile "pg";
  homeDir = utils.stateFile "pg-home";

  settings = {
    listen_addresses = "127.0.0.1";
    timezone = "UTC";
    log_timezone = "UTC";
    logging_collector = "on";
    log_directory = "${dataDir}/log";
    log_filename = "postgresql.log";
    log_checkpoints = "off";
    shared_preload_libraries = "pg_duckdb";
    "duckdb.extension_directory" = "${pg_duckdb}/lib/pg_duckdb/extensions";
    "duckdb.autoinstall_known_extensions" = "off";
    "duckdb.allow_community_extensions" = "on";
    "duckdb.unsafe_allow_execution_inside_functions" = "on";
  };

  options = [
    "-D"
    dataDir
    "-p"
    port
    "-k"
    dataDir
  ]
  ++ lib.concatLists (
    lib.mapAttrsToList (name: value: [
      "-c"
      "${name}=${value}"
    ]) settings
  );

  pgCtl = "${server}/bin/pg_ctl -D ${quote dataDir}";
  psql = "${server}/bin/psql -X -h 127.0.0.1 -p ${port} -U ${postgres.user} -d postgres -v ON_ERROR_STOP=1";

in
{
  packages = [
    pkgs.goose
    pkgs.minijinja
    server
  ];

  env = {
    TEST_POSTGRES_PORT = port;
    LOCALE_ARCHIVE = "${pkgs.glibcLocales}/lib/locale/locale-archive";
  };

  tasks."pg:init" = {
    description = "Initialize an empty native test database with the baked DuckDB extensions.";
    before = [ (utils.processTask "pg") ];
    status = "${pgCtl} status";
    exec = lib.getExe (
      pkgs.writeShellApplication {
        name = "pg-init";
        text = ''
          export HOME=${quote homeDir}

          rm -rf -- ${quote dataDir} ${quote homeDir}
          mkdir -p ${quote homeDir}
          cp -r --no-preserve=mode ${pg_duckdb}/share/pg_duckdb/home/. ${quote homeDir}/

          ${server}/bin/initdb -D ${quote dataDir} -U ${postgres.user} --auth=trust --locale=C --encoding=UTF8

          ${pgCtl} -l ${quote "${dataDir}/startup.log"} -o ${quote (lib.escapeShellArgs options)} -w start
          trap ${quote "${pgCtl} -m fast -w stop"} EXIT

          ${server}/bin/createdb -h 127.0.0.1 -p ${port} -U ${postgres.user} test
          ${psql} -c 'CREATE EXTENSION pg_duckdb'
          ${psql} -c 'DROP EXTENSION pg_duckdb'
        '';
      }
    );
  };

  processes.pg =
    utils.mkProcess {
      command = [ "${server}/bin/postgres" ] ++ options;
      env.HOME = homeDir;
    }
    // {
      ports.main.allocate = 15432;
      ready = utils.probes.command [
        "${server}/bin/pg_isready"
        "-h"
        "127.0.0.1"
        "-p"
        port
        "-U"
        postgres.user
        "-d"
        "test"
      ];
    };
}
