{
  lib,
  postgresql_18,
  runCommand,
  clang,
  clang-tools,
  cppcheck,
  gcc,
  binutils,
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

  # Inspect one shared library for the protections that the build must keep.
  # The Nix wrapper and PGXS set them, so the check reads the result, not the flags.
  hardeningScript = library: ''
    status=0
    fail() {
      echo "hardening: $1" >&2
      status=1
    }
    lib=${library}

    readelf -lW "$lib" | grep -q 'GNU_RELRO' || fail "no RELRO segment"
    readelf -dW "$lib" | grep -q 'BIND_NOW' || fail "no BIND_NOW (lazy binding)"
    ! readelf -lW "$lib" | grep 'GNU_STACK' | grep -q 'RWE' || fail "executable stack"
    ! readelf -dW "$lib" | grep -qE 'RPATH|RUNPATH.*/nix/store' || fail "RPATH or a store RUNPATH"
    nm -D "$lib" | grep -q '__stack_chk_fail' || fail "no stack protector"
    nm -D "$lib" | grep -qE ' U __.*_chk' || fail "no fortified libc call"

    exported="$(nm -D --defined-only "$lib" | awk '$2 == "T" || $2 == "D" || $2 == "B" { print $3 }' | sort | tr '\n' ' ')"
    expected="Pg_magic_func pg_data_proxy_handler pg_data_proxy_validator pg_finfo_pg_data_proxy_handler pg_finfo_pg_data_proxy_validator "
    [ "$exported" = "$expected" ] || fail "exported symbols differ: $exported"

    needed="$(readelf -dW "$lib" | sed -n 's/.*NEEDED.*\[\(.*\)\]/\1/p' | grep -v '^libc\.so' || true)"
    [ -z "$needed" ] || fail "runtime dependency besides libc: $needed"
    [ $status -eq 0 ]
  '';

  # Print the compile and link commands that make would run, and fail when one command
  # repeats a hardening flag. PGXS repeats -fvisibility=hidden on the link line, which has
  # no effect, so the check names the flags whose repeat can change the result.
  flagsScript = extra: ''
    make -n -B PG_CONFIG=pg_config ${extra} > commands.txt
    grep -q 'src/' commands.txt || { echo "flags: make printed no compile command" >&2; exit 1; }
    status=0
    while read -r line; do
      repeated="$(printf '%s\n' $line | grep -E '^-(D_FORTIFY_SOURCE|fstack-protector|fPIC|fPIE|flto|fno-plt|Wl,-z)' | sort | uniq -d)"
      if [ -n "$repeated" ]; then
        echo "flags: repeated in one command: $repeated" >&2
        status=1
      fi
    done < commands.txt
    [ $status -eq 0 ]
  '';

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
        includes="-I$server -I$internal -D_GNU_SOURCE"
        flags="-isystem $server -isystem $internal -D_GNU_SOURCE $(pg_config --cppflags)"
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
          ${lib.concatMapStringsSep " " (name: "-Wno-${name}") clangDisabledWarnings} \
          $flags "$source"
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
          $flags "$source"
        done
      '';
      hardening = runCommand "pg_data_proxy-hardening" { nativeBuildInputs = [ binutils ]; } ''
        ${hardeningScript "${finalAttrs.finalPackage}/lib/pg_data_proxy.so"}
        touch $out
      '';
      flags = mkSourceCheck "flags" [ ] ''
        ${flagsScript ""}
      '';

      # Negative controls: each weakened input must make its check fail.
      hardening-control =
        runCommand "pg_data_proxy-hardening-control"
          {
            nativeBuildInputs = [
              gcc
              binutils
            ];
          }
          ''
            echo 'int f(void){return 1;}' > weak.c
            gcc -shared -fPIC -fno-stack-protector -Wl,-z,norelro -Wl,-z,lazy -Wl,-z,execstack -o weak.so weak.c
            if ( ${hardeningScript "weak.so"} ) 2> reasons.txt; then
              echo "the hardening check accepted a weakened library" >&2
              exit 1
            fi
            for reason in "no RELRO" "no BIND_NOW" "executable stack" "no stack protector" "exported symbols differ"; do
              grep -q "$reason" reasons.txt || { echo "missing reason: $reason" >&2; cat reasons.txt >&2; exit 1; }
            done
            touch $out
          '';
      flags-control = mkSourceCheck "flags-control" [ ] ''
        if ( ${flagsScript "PG_CFLAGS=-fPIC"} ) 2> reasons.txt; then
          echo "the flags check accepted a repeated flag" >&2
          exit 1
        fi
        grep -q 'repeated in one command' reasons.txt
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
