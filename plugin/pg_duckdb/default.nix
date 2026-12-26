{
  inputs,
  stdenvNoCC,
  stdenv,
  autoPatchelfHook,
  extensions,
}:
stdenvNoCC.mkDerivation {
  pname = "pg_duckdb";
  version = "1.2.2";
  src = inputs.pg-duckdb;
  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];
  dontAutoPatchelf = true;
  dontPatchELF = true;
  dontStrip = true;
  installPhase = ''
    mkdir -p "$out/lib/pg_duckdb" "$out/share/postgresql/extension" "$out/share/pg_duckdb/home/.duckdb"
    cp lib/pg_duckdb.so "$out/lib/"
    cp extension/* "$out/share/postgresql/extension/"
    cp -r ${extensions}/extensions "$out/lib/pg_duckdb/extensions"
    cp -r ${extensions}/extension_repositories "$out/share/pg_duckdb/home/.duckdb/extension_repositories"
  '';
  postFixup = ''
    autoPatchelf "$out/lib/pg_duckdb.so"
  '';
}
