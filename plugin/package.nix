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
      ./extensions
      ./include
      ./pg_data_proxy.control
      ./pg_data_proxy--1.0.0.sql
    ];
  };

  clangDisabledWarnings = [
    "cast-align" # Node and Expr casts follow the PostgreSQL node tag convention.
    "used-but-marked-unused" # snprintf is a macro for pg_snprintf.
    "gnu-statement-expression-from-macro-expansion" # castNode, lfirst_node and others expand to statement expressions.
    "c++-keyword" # PostgreSQL names such as private and operator are valid C.
    "switch-default" # We list every enum value, so a default label hides new values.
    "covered-switch-default"
    "reserved-identifier" # PostgreSQL headers define names that start with an underscore.
    "reserved-macro-identifier"
    "padded" # Struct layout is not tuned for padding.
    "unsafe-buffer-usage" # Every array index and pointer step would need a span type.
    "pre-c11-compat" # We build with C11.
    "atomic-implicit-seq-cst" # PostgreSQL atomics use the default ordering.
    "implicit-void-ptr-cast" # PostgreSQL allocators return void pointers.
    "unused-command-line-argument" # The same flags go to every compile.
  ];

  mkSourceCheck =
    name: tools: script:
    runCommand "pg_data_proxy-${name}"
      {
        nativeBuildInputs = tools ++ [ postgresql_18.pg_config ];
      }
      ''
        cp -r --no-preserve=mode ${sources} work && cd work
        server="$(pg_config --includedir-server)"
        internal="$(pg_config --includedir)/internal"
        includes="-Iinclude -I$server -I$internal -D_GNU_SOURCE"
        flags="-Iinclude -isystem $server -isystem $internal -D_GNU_SOURCE $(pg_config --cppflags)"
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
    hardeningEnable = [
      "stackprotector"
      "fortify"
      "relro"
      "bindnow"
      "trivialautovarinit"
    ];

    passthru.tarball = runCommand "pg_data_proxy-tarball" { } ''
      mkdir -p stage/pg_data_proxy "$out"
      cp -rL ${finalAttrs.finalPackage}/lib ${finalAttrs.finalPackage}/share ${finalAttrs.finalPackage}/include stage/pg_data_proxy/
      chmod -R u+w stage
      tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='@0' -C stage -cf - pg_data_proxy \
        | gzip --no-name > "$out/pg_data_proxy.tar.gz"
    '';

    passthru.testBackend =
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
          clang-format --style=file:${./.clang-format} --dry-run --Werror ${./tests/lib/backend.c}
          clang -shared -fPIC -Wall -Wextra -Werror \
            -isystem "$(pg_config --includedir-server)" -I${./include} \
            ${./tests/lib/backend.c} -o "$out/pg_data_proxy_test_backend.so"
        '';

    passthru.checks = {
      format =
        mkSourceCheck "format"
          [
            clang-tools
          ]
          "clang-format --dry-run --Werror src/*.c src/*.h include/*.h extensions/duckdb/src/*.c extensions/duckdb/src/*.h";
      clang-warnings = mkSourceCheck "clang-warnings" [ clang ] ''
        for source in src/*.c extensions/duckdb/src/*.c; do
          clang -O2 -c -o /dev/null -Werror -Weverything \
          ${lib.concatMapStringsSep " " (name: "-Wno-${name}") clangDisabledWarnings} \
          $flags "$source"
        done
      '';
      gcc-warnings = mkSourceCheck "gcc-warnings" [ gcc ] ''
        for source in src/*.c extensions/duckdb/src/*.c; do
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
          $flags "$source"
        done
      '';
      tidy = mkSourceCheck "tidy" [
        clang-tools
      ] "clang-tidy --config-file=.clang-tidy src/*.c extensions/duckdb/src/*.c -- $flags";
      cppcheck = mkSourceCheck "cppcheck" [ cppcheck ] ''
        cppcheck $includes '-DPG_MODULE_MAGIC_EXT(...)=' -D__GNUC__=4 -D__GNUC_MINOR__=2 \
          --enable=warning,style,performance,portability --inconclusive --check-level=exhaustive \
          --std=c11 --language=c --inline-suppr --suppress='*:/nix/store/*' \
          --suppress=intToPointerCast --error-exitcode=1 src extensions/duckdb/src
      '';
    };
  })
) { }
