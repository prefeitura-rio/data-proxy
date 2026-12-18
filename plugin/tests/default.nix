{
  core,
  lib,
  linkFarm,
  writeText,
  postgresql_18,
  runCommand,
  clang,
  clang-tools,
}:
let
  testBackend =
    runCommand "pg_data_proxy-test-backend"
      {
        nativeBuildInputs = [
          clang
          clang-tools
          postgresql_18.pg_config
        ];
      }
      ''
        mkdir -p "$out"
        clang-format --style=file:${../.clang-format} --dry-run --Werror ${./shared/lib/backend.c}
        clang -shared -fPIC -Wall -Wextra -Werror \
          -isystem "$(pg_config --includedir-server)" -I${../include} \
          ${./shared/lib/backend.c} -o "$out/pg_data_proxy_test_backend.so"
      '';

  migration = lib.splitString "-- +goose Down" (
    builtins.readFile ../../migrations/console/00038_pg_data_proxy.sql
  );
  migrations = linkFarm "pg_data_proxy-test-migrations" [
    {
      name = "up.sql";
      path = writeText "up.sql" (builtins.head migration);
    }
    {
      name = "down.sql";
      path = writeText "down.sql" (builtins.elemAt migration 1);
    }
  ];
  postgres = postgresql_18.withPackages (_: [ core ]);
  regress = runCommand "pg_data_proxy-regress" { } ''
    mkdir -p "$out"
    export PLUGIN_TEST_BACKEND=${testBackend}/pg_data_proxy_test_backend.so
    export PLUGIN_SHARED_FIXTURES=${./shared/fixtures}
    export PLUGIN_CORE_FIXTURES=${./core/regress}/fixtures
    export PLUGIN_MIGRATION_DIR=${migrations}
    ${postgresql_18.dev}/lib/pgxs/src/test/regress/pg_regress \
      --temp-instance="$TMPDIR/postgres" \
      --bindir=${postgres}/bin \
      --inputdir=${./core/regress} \
      --outputdir="$out" --encoding=UTF8 \
      --schedule=${./core/regress/parallel_schedule}
    export PGOPTIONS="-c test.sdk_fixture=${./shared/fixtures/sdk.sql}"
    export PG_TEST_TIMEOUT_DEFAULT=10
    ${postgresql_18.dev}/lib/pgxs/src/test/isolation/pg_isolation_regress \
      --temp-instance="$TMPDIR/isolation" --bindir=${postgres}/bin \
      --inputdir=${./core/isolation} --outputdir="$out/isolation" \
      --schedule=${./core/isolation/isolation_schedule}
  '';

  coreTarball = runCommand "pg_data_proxy-tested-tarball" { } ''
    test -e ${regress}
    ln -s ${core.passthru.tarball} "$out"
  '';
in
{
  inherit testBackend regress coreTarball;
}
