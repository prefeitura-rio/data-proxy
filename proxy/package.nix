{
  lib,
  pkgs,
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

  luaRuntime = pkgs.luajit.withPackages (ps: [
    ps.lua-resty-http
    ps.penlight
    ps.luafilesystem
    tableshape
  ]);

  luaTree =
    name: subdir:
    pkgs.symlinkJoin {
      inherit name;
      paths = [
        "${luaRuntime}/${subdir}"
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

in
{
  inherit luaRuntime layout;
}
