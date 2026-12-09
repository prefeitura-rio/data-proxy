{
  lib,
  postgresql_18,
  runCommand,
  clang,
  clang-tools,
  cppcheck,
  gcc,
}:
let
  sources = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Makefile
      ./.clang-format
      ./.clang-tidy
      ./src
      ./pg_data_proxy.control
      ./pg_data_proxy--1.0.0.sql
    ];
  };

  mkSourceCheck =
    name: tools: script:
    runCommand "pg_data_proxy-${name}"
      {
        nativeBuildInputs = tools ++ [ postgresql_18.pg_config ];
      }
      ''
        cp -r --no-preserve=mode ${sources} work && cd work
        includes="-I$(pg_config --includedir-server) -I$(pg_config --includedir)/internal -D_GNU_SOURCE"
        system_includes="-isystem $(pg_config --includedir-server) -isystem $(pg_config --includedir)/internal -D_GNU_SOURCE"
        flags="$includes $(pg_config --cppflags)"
        system_flags="$system_includes $(pg_config --cppflags)"
        ${script}
        touch $out
      '';
in
postgresql_18.pkgs.callPackage (
  { postgresqlBuildExtension }:
  postgresqlBuildExtension (finalAttrs: {
    pname = "pg_data_proxy";
    version = "1.0.0";
    enableUpdateScript = false;
    src = sources;
    allowedReferences = [ ];
    env.NIX_DONT_SET_RPATH = "1";

    passthru.tarball = runCommand "pg_data_proxy-tarball" { } ''
      mkdir -p stage/pg_data_proxy "$out"
      cp -rL ${finalAttrs.finalPackage}/lib ${finalAttrs.finalPackage}/share stage/pg_data_proxy/
      chmod -R u+w stage
      tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='@0' -C stage -cf - pg_data_proxy \
        | gzip --no-name > "$out/pg_data_proxy.tar.gz"
    '';

    passthru.checks = {
      format = mkSourceCheck "format" [ clang-tools ] "clang-format --dry-run --Werror src/*.c src/*.h";
      clang-warnings = mkSourceCheck "clang-warnings" [ clang ] ''
        for source in src/*.c; do
          clang -O2 -c -o /dev/null -Werror -Weverything \
          -Wno-unused-command-line-argument -Wno-padded -Wno-unsafe-buffer-usage \
          -Wno-reserved-identifier -Wno-reserved-macro-identifier -Wno-pre-c11-compat \
          -Wno-atomic-implicit-seq-cst -Wno-c++-keyword -Wno-implicit-void-ptr-cast \
          -Wno-cast-align -Wno-switch-default -Wno-covered-switch-default \
          -Wno-used-but-marked-unused -Wno-gnu-statement-expression-from-macro-expansion \
          $system_flags "$source"
        done
      '';
      gcc-warnings = mkSourceCheck "gcc-warnings" [ gcc ] ''
        for source in src/*.c; do
          gcc -O2 -c -o /dev/null -Werror -fanalyzer \
          -Wall -Wextra -Wpedantic -Wshadow -Wconversion -Wsign-conversion -Wformat=2 -Wformat-signedness \
          -Wformat-overflow=2 -Wformat-truncation=2 -Wstrict-prototypes -Wmissing-prototypes \
          -Wmissing-declarations -Wold-style-definition -Wnested-externs -Wbad-function-cast \
          -Wjump-misses-init -Wnull-dereference -Wduplicated-cond -Wduplicated-branches -Wlogical-op \
          -Wcast-qual -Wcast-align=strict -Wwrite-strings -Wundef -Wvla -Walloca -Wswitch-enum \
          -Wfloat-equal -Wdouble-promotion -Warray-bounds=2 -Wstringop-overflow=4 -Wshift-overflow=2 \
          -Wimplicit-fallthrough=5 -Wunused-macros -Wunused-const-variable=2 -Wtrampolines \
          -Wstack-protector -Wdate-time -Wpacked -Winit-self -Wmissing-include-dirs -Wenum-conversion \
          -Wmismatched-dealloc -Wuse-after-free=3 -Wdangling-pointer=2 -Wtrivial-auto-var-init \
          $system_flags "$source"
        done
      '';
      tidy = mkSourceCheck "tidy" [
        clang-tools
      ] "clang-tidy --config-file=.clang-tidy src/*.c -- $flags";
      cppcheck = mkSourceCheck "cppcheck" [ cppcheck ] ''
        cppcheck $includes '-DPG_MODULE_MAGIC_EXT(...)=' -D__GNUC__=4 -D__GNUC_MINOR__=2 \
          --enable=warning,style,performance,portability --inconclusive --check-level=exhaustive \
          --std=c11 --language=c --inline-suppr --suppress='*:/nix/store/*' --error-exitcode=1 src
      '';
    };
  })
) { }
