{
  inputs,
  lib,
  stdenvNoCC,
  stdenv,
  autoPatchelfHook,
  gzip,
}:
let
  version = "v2.0.1";
  platform = "linux_amd64";

  extensions = {
    ducklake.src = inputs.duckdb-ducklake;
    postgres_scanner.src = inputs.duckdb-postgres;
    bigquery.src = inputs.duckdb-bigquery;
    datasketches = {
      src = inputs.duckdb-datasketches;
      repository = "query.farm";
    };
  };

  install =
    name: extension:
    let
      destination =
        if extension ? repository then "$directory/repositories/${extension.repository}" else "$directory";
    in
    ''
      mkdir -p "${destination}"
      gunzip -c ${extension.src} > "${destination}/${name}.duckdb_extension"
      cp ${./info}/${name}.duckdb_extension.info "${destination}/"
    '';

  repositories = "$out/share/pg_duckdb/home/.duckdb/extension_repositories";
in
stdenvNoCC.mkDerivation {
  pname = "pg_duckdb";
  version = "1.2.2";
  src = inputs.pg-duckdb;
  nativeBuildInputs = [
    autoPatchelfHook
    gzip
  ];
  buildInputs = [ stdenv.cc.cc.lib ];
  dontAutoPatchelf = true;
  dontPatchELF = true;
  dontStrip = true;
  installPhase = ''
    mkdir -p "$out/lib" "$out/share/postgresql/extension"
    cp lib/pg_duckdb.so "$out/lib/"
    cp extension/* "$out/share/postgresql/extension/"

    directory="$out/lib/pg_duckdb/extensions/${version}/${platform}"

    ${lib.concatStringsSep "\n" (lib.mapAttrsToList install extensions)}

    mkdir -p "${repositories}"
    cp ${./query.farm.duckdb_extension.repo.json} "${repositories}/query.farm.duckdb_extension.repo.json"
  '';
  postFixup = ''
    autoPatchelf "$out/lib/pg_duckdb.so"
  '';
}
