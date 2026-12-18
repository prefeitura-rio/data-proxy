{

  lib,
  pkgs,
  data,
  utils,
  ...
}:
let
  inherit (data.credentials) postgres;

  pgDuckdb = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "pg_duckdb";
    version = "1.2.2";
    src = pkgs.fetchurl {
      url = "https://github.com/duckdb/pg_duckdb/releases/download/v${finalAttrs.version}/pg_duckdb-pg18-linux-${
        {
          x86_64-linux = "x86_64";
          aarch64-linux = "aarch64";
        }
        .${pkgs.stdenv.hostPlatform.system}
      }.tar.gz";
      sha256 =
        {
          x86_64-linux = "afd0b35dfc94354f20e7c53ef2bf40cab3a7046f0185d45b826c4b29b33d5547";
          aarch64-linux = "2145df55d302b0fab6b842c2f75d54f0f0f78575497b604f67349f21aeeb76ef";
        }
        .${pkgs.stdenv.hostPlatform.system};
    };
    nativeBuildInputs = [ pkgs.autoPatchelfHook ];
    buildInputs = [ pkgs.stdenv.cc.cc.lib ];
    dontBuild = true;
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/lib" "$out/share/postgresql/extension"
      cp lib/pg_duckdb.so "$out/lib/"
      cp extension/* "$out/share/postgresql/extension/"
      runHook postInstall
    '';
  });
  server = pkgs.postgresql_18.withPackages (ps: [
    ps.postgis
    pgDuckdb
    (pkgs.callPackage ../../plugin/package.nix { })
    (pkgs.callPackage ../../plugin/extensions/duckdb/package.nix { })
  ]);
  dataDir = utils.stateFile "pg";
  extensionDir = utils.stateFile "duckdb-extensions/${pgDuckdb.version}";
  port = toString (data.port "pg" "main");
  options = [
    "-D"
    dataDir
    "-p"
    port
    "-k"
    dataDir
    "-c"
    "listen_addresses=127.0.0.1"
    "-c"
    "timezone=UTC"
    "-c"
    "log_timezone=UTC"
    "-c"
    "shared_preload_libraries=pg_duckdb"
    "-c"
    "duckdb.extension_directory=${extensionDir}"
    "-c"
    "duckdb.allow_unsigned_extensions=on"
    "-c"
    "duckdb.allow_community_extensions=on"
    "-c"
    "duckdb.unsafe_allow_execution_inside_functions=on"
  ];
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
    description = "Initialize an empty native test database and cache DuckDB extensions.";
    before = [ (utils.processTask "pg") ];
    status = "${server}/bin/pg_ctl -D ${lib.escapeShellArg dataDir} status";
    exec = ''
      export HOME=${lib.escapeShellArg dataDir}

      rm -rf -- ${lib.escapeShellArg dataDir}

      mkdir -p ${lib.escapeShellArg dataDir} ${lib.escapeShellArg extensionDir}

      ${server}/bin/initdb -D ${lib.escapeShellArg dataDir} -U ${postgres.user} \
        --auth=trust --locale=en_US.UTF-8 --encoding=UTF8

      ${server}/bin/pg_ctl -D ${lib.escapeShellArg dataDir} \
        -o ${lib.escapeShellArg (lib.escapeShellArgs options)} -w start

      trap ${lib.escapeShellArg "${server}/bin/pg_ctl -D ${lib.escapeShellArg dataDir} -m fast -w stop"} EXIT

      ${server}/bin/createdb -h 127.0.0.1 -p ${port} -U ${postgres.user} test

      ${server}/bin/psql -X -h 127.0.0.1 -p ${port} -U ${postgres.user} -d postgres -v ON_ERROR_STOP=1 <<'SQL'
      CREATE EXTENSION pg_duckdb;

      SELECT duckdb.raw_query('CREATE EXTENSION REPOSITORY IF NOT EXISTS query.farm');
      SQL

      if [ ! -f ${lib.escapeShellArg "${extensionDir}/.installed"} ]; then
        ${server}/bin/psql -X -h 127.0.0.1 -p ${port} -U ${postgres.user} -d postgres -v ON_ERROR_STOP=1 <<'SQL'
      SELECT duckdb.raw_query($duck$
        SELECT CASE
          WHEN install_mode = 'STATICALLY_LINKED' THEN true
          ELSE error('httpfs must be statically linked')
        END
        FROM duckdb_extensions()
        WHERE extension_name = 'httpfs'
      $duck$);

      SELECT duckdb.install_extension('postgres');

      SELECT duckdb.install_extension('ducklake');

      SELECT duckdb.install_extension('bigquery', 'community');

      SELECT duckdb.raw_query($duck$
        CREATE EXTENSION REPOSITORY IF NOT EXISTS query.farm;

        INSTALL datasketches FROM query.farm;

        LOAD datasketches FROM query.farm;
      $duck$);
      SQL

        touch ${lib.escapeShellArg "${extensionDir}/.installed"}
      fi

      ${server}/bin/psql -X -h 127.0.0.1 -p ${port} -U ${postgres.user} -d postgres -v ON_ERROR_STOP=1 -c 'DROP EXTENSION pg_duckdb'
    '';
  };

  processes.pg =
    utils.mkProcess {
      command = [ "${server}/bin/postgres" ] ++ options;
      env.HOME = dataDir;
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
