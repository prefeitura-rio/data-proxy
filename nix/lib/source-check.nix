{ runCommand, postgresql_18 }:
{
  name,
  sources,
  subdir ? ".",
}:
check: tools: script:
runCommand "${name}-${check}"
  {
    nativeBuildInputs = tools ++ [ postgresql_18.pg_config ];
  }
  ''
    cp -r --no-preserve=mode ${sources} work
    cd work
    root="$PWD"
    cd ${subdir}
    server="$(pg_config --includedir-server)"
    internal="$(pg_config --includedir)/internal"
    includes="-I$root/include -I$server -I$internal -D_GNU_SOURCE"
    flags="-I$root/include -isystem $server -isystem $internal -D_GNU_SOURCE $(pg_config --cppflags)"
    ${script}
    touch "$out"
  ''
