{
  lib,
  postgresql_18,
  cmocka,
  pkg-config,
  xmake,
  clang-tools,
  cppcheck,
}:
let
  rootFiles = builtins.readDir ./.;
  dataFiles = lib.filter (
    name: rootFiles.${name} == "regular" && (lib.hasSuffix ".sql" name || lib.hasSuffix ".control" name)
  ) (builtins.attrNames rootFiles);
  cFiles =
    directory:
    if builtins.pathExists directory then
      lib.fileset.fileFilter (file: file.hasExt "c" || file.hasExt "h") directory
    else
      lib.fileset.empty;
in
postgresql_18.pkgs.callPackage (
  { postgresqlBuildExtension, llvm }:
  postgresqlBuildExtension {
    pname = "data-proxy-plugin";
    version = "1.0.0";
    enableUpdateScript = false;
    nativeBuildInputs = [
      xmake
      pkg-config
      llvm
    ];
    checkInputs = [ cmocka ];
    nativeCheckInputs = [
      clang-tools
      cppcheck
    ];
    doCheck = true;
    configurePhase = ''
      runHook preConfigure
      export XMAKE_GLOBALDIR="$TMPDIR/xmake"
      xmake f --yes
      runHook postConfigure
    '';
    buildPhase = ''
      runHook preBuild
      xmake build --yes data_proxy_plugin
      runHook postBuild
    '';
    checkPhase = ''
      runHook preCheck
      xmake verify
      runHook postCheck
    '';
    installPhase = ''
      runHook preInstall
      xmake install --yes --installdir="$out" data_proxy_plugin
      runHook postInstall
    '';
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions (
        [
          ./xmake.lua
          ./.clang-format
          ./.clang-tidy
          (lib.fileset.fileFilter (file: file.hasExt "lua") ./modules)
          (cFiles ./src)
          (cFiles ./tests)
        ]
        ++ map (name: ./. + "/${name}") dataFiles
      );
    };
  }
) { }
