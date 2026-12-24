{
  lib,
  pkgs,
  utils,
  tableshapeSource,
}:
let
  tableshape = pkgs.luajitPackages.buildLuarocksPackage {
    pname = "tableshape";
    version = "2.8.0";
    rockspecVersion = "dev-1";
    src = tableshapeSource;
    knownRockspec = "${tableshapeSource}/tableshape-dev-1.rockspec";
  };

  runtimePackages = with pkgs.luajitPackages; [
    lua-resty-http
    penlight
    luafilesystem
    tableshape
  ];

  runtime = pkgs.luajit.withPackages (_: runtimePackages);

  luaTree =
    name: subdir:
    pkgs.symlinkJoin {
      inherit name;
      paths = [
        "${runtime}/${subdir}"
        "${pkgs.openresty}/lualib"
      ];
    };

  layout = pkgs.linkFarm "proxy-layout" [
    {
      name = "usr/local/openresty/site/lualib/proxy";
      path = "${
        lib.fileset.toSource {
          root = ./src;
          fileset = ./src/proxy;
        }
      }/proxy";
    }
    {
      name = "opt/data-proxy/rocks";
      path = luaTree "proxy-lua" "share/lua/5.1";
    }
    {
      name = "opt/data-proxy/lib";
      path = luaTree "proxy-native-lua" "lib/lua/5.1";
    }
  ];

  nginxConf = "/usr/local/openresty/nginx/conf/nginx.conf";
in
{
  inherit runtime runtimePackages;

  image = utils.mkImage {
    name = "data-proxy-proxy";
    uid = 10001;
    user = "proxy";
    packages = [
      pkgs.openresty
      layout
    ];
    rootCommands = ''
      mkdir -p ${dirOf (lib.removePrefix "/" nginxConf)}
      touch ${lib.removePrefix "/" nginxConf}
    '';
    config = {
      Cmd = [
        "openresty"
        "-e"
        "/dev/stderr"
        "-p"
        "/tmp/"
        "-c"
        nginxConf
        "-g"
        "daemon off;"
      ];
      ExposedPorts."8080/tcp" = { };
    };
  };
}
