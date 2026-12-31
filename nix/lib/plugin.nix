{
  lib,
  utils,
  postgresql_18,
  clang,
  clang-tools,
  cppcheck,
  gcc,
  llvmPackages,
}:
{
  name,
  version,
  sources,
  subdir ? ".",
}:
let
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

  gccWarnings = lib.concatStringsSep " " [
    "-Wall" # The standard set of common warnings.
    "-Wextra" # More warnings that -Wall omits.
    "-Wpedantic" # Code must follow ISO C.
    "-Wshadow" # A local name must not hide another name.
    "-Wconversion" # Implicit conversions that change a value.
    "-Wsign-conversion" # Implicit conversions between signed and unsigned.
    "-Wformat=2" # Strict checks of printf-style format strings.
    "-Wformat-signedness" # Format specifiers must match the signedness of the argument.
    "-Wformat-overflow=2" # Formatted output must not overflow its buffer.
    "-Wformat-truncation=2" # Formatted output must not truncate silently.
    "-Wstrict-prototypes" # Every function declaration lists its parameter types.
    "-Wmissing-prototypes" # A global function needs a prior prototype.
    "-Wmissing-declarations" # A global function needs a prior declaration.
    "-Wold-style-definition" # No K&R function definitions.
    "-Wnested-externs" # No extern declarations inside a function.
    "-Wbad-function-cast" # A call result must not cast to a non-matching type.
    "-Wjump-misses-init" # A goto or switch must not skip an initialization.
    "-Wnull-dereference" # Paths that dereference a null pointer.
    "-Wduplicated-cond" # The same condition in an if-else chain.
    "-Wduplicated-branches" # Identical branches of an if or else.
    "-Wlogical-op" # Suspicious logical operands.
    "-Wcast-qual" # A cast must not drop const or volatile.
    "-Wcast-align=strict" # A cast must not increase the alignment requirement.
    "-Wwrite-strings" # A string literal has type const char *.
    "-Wundef" # No undefined identifier in an #if.
    "-Wvla" # No variable-length arrays.
    "-Walloca" # No alloca calls.
    "-Wswitch-enum" # A switch on an enum names every value.
    "-Wfloat-equal" # No equality test on floating-point values.
    "-Wdouble-promotion" # No implicit float to double promotion.
    "-Warray-bounds=2" # Strict array bounds checks.
    "-Wstringop-overflow=4" # String functions must not overflow their destination.
    "-Wshift-overflow=2" # A left shift must not overflow.
    "-Wimplicit-fallthrough=5" # Every switch fallthrough needs an explicit marker.
    "-Wunused-macros" # No unused macro in the main file.
    "-Wunused-const-variable=2" # No unused const variable.
    "-Wtrampolines" # No nested function that needs an executable stack.
    "-Wstack-protector" # A function that the stack protector skips.
    "-Wdate-time" # No __DATE__ or __TIME__, so builds stay reproducible.
    "-Wpacked" # A packed attribute must have an effect.
    "-Winit-self" # A variable must not initialize itself.
    "-Wmissing-include-dirs" # Every include directory exists.
    "-Wenum-conversion" # No implicit conversion between enum types.
    "-Wmismatched-dealloc" # A free function must match its allocator.
    "-Wuse-after-free=3" # No use of a freed pointer.
    "-Wdangling-pointer=2" # No pointer to an object that left its scope.
    "-Wtrivial-auto-var-init" # An automatic variable must not skip the hardening init.
  ];

  mkSourceCheck = utils.mkSourceCheck { inherit name sources subdir; };

  checks = {
    clang-format = mkSourceCheck "format" [ clang-tools ] ''
      clang-format --style=file:$root/.clang-format --dry-run --Werror src/*.c src/*.h $root/include/*.h
    '';

    clang-warnings = mkSourceCheck "clang-warnings" [ clang ] ''
      for source in src/*.c; do
        clang -O2 -c -o /dev/null -Werror -Weverything \
        ${lib.concatMapStringsSep " " (name: "-Wno-${name}") clangDisabledWarnings} \
        $flags "$source"
      done
    '';

    gcc-warnings = mkSourceCheck "gcc-warnings" [ gcc ] ''
      for source in src/*.c; do
        gcc -O2 -c -o /dev/null -Werror -fanalyzer ${gccWarnings} $flags "$source"
      done
    '';

    clang-tidy = mkSourceCheck "tidy" [ clang-tools ] ''
      clang-tidy --config-file=$root/.clang-tidy src/*.c -- $flags
    '';

    cppcheck = mkSourceCheck "cppcheck" [ cppcheck ] ''
      cppcheck $includes '-DPG_MODULE_MAGIC_EXT(...)=' -D__GNUC__=4 -D__GNUC_MINOR__=2 \
        --enable=warning,style,performance,portability --inconclusive --check-level=exhaustive \
        --std=c11 --language=c --inline-suppr --suppress='*:/nix/store/*' \
        --suppress=intToPointerCast --error-exitcode=1 src
    '';
  };

  build = postgresql_18.pkgs.callPackage (
    { postgresqlBuildExtension }:
    postgresqlBuildExtension {
      pname = name;
      inherit version;
      enableUpdateScript = false;
      src = sources;
      sourceRoot = "source/${subdir}";
      allowedReferences = [ ];
      env.NIX_DONT_SET_RPATH = "1";
      hardeningEnable = [
        "stackprotector"
        "fortify"
        "relro"
        "bindnow"
        "trivialautovarinit"
      ];
    }
  ) { };

in
build.overrideAttrs (old: {
  passthru = (old.passthru or { }) // {
    inherit checks;
    sanitized = build.overrideAttrs (old: {
      pname = "${name}-ubsan";
      allowedReferences = null;
      env = builtins.removeAttrs (old.env or { }) [ "NIX_DONT_SET_RPATH" ];
      postPatch = (old.postPatch or "") + ''
        substituteInPlace Makefile --replace-fail 'include $(PGXS)' '
        PG_CFLAGS += -fsanitize=undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
        PG_LDFLAGS += -fsanitize=undefined -shared-libsan -Wl,-rpath,${llvmPackages.compiler-rt}/lib/linux
        include $(PGXS)'
      '';
      doInstallCheck = true;
      installCheckPhase = ''
        runHook preInstallCheck
        nm -D "$out/lib/${name}.so" | grep '__ubsan_handle_' > /dev/null
        runHook postInstallCheck
      '';
    });
  };
})
