{
  inputs,
  lib,
  runCommand,
  gzip,
}:
let
  version = "v2.0.1";
  platform = "linux_amd64";

  available = {
    httpfs.src = inputs.duckdb-httpfs;
    ducklake.src = inputs.duckdb-ducklake;
    postgres_scanner.src = inputs.duckdb-postgres;
    bigquery.src = inputs.duckdb-bigquery;
    datasketches = {
      src = inputs.duckdb-datasketches;
      repository = "query.farm";
    };
  };

  install =
    name:
    let
      extension = available.${name};
      destination =
        if extension ? repository then "$directory/repositories/${extension.repository}" else "$directory";
    in
    ''
      mkdir -p "${destination}"
      gunzip -c ${extension.src} > "${destination}/${name}.duckdb_extension"
      cp ${./info}/${name}.duckdb_extension.info "${destination}/"
    '';
in
names:
runCommand "duckdb-extensions" { nativeBuildInputs = [ gzip ]; } ''
  directory=$out/extensions/${version}/${platform}

  ${lib.concatMapStringsSep "\n" install names}

  ${lib.optionalString (lib.any (name: available.${name} ? repository) names) ''
    mkdir -p $out/extension_repositories
    cp ${./query.farm.duckdb_extension.repo.json} $out/extension_repositories/query.farm.duckdb_extension.repo.json
  ''}
''
