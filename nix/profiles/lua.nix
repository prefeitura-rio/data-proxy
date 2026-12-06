{ ... }:
{
  profiles.lua = {
    extends = [ "base" ];
    module =
      { pkgs, ... }:
      {
        key = "data-proxy-lua";
        env.LLS_CHECK_LEVEL = "Hint";
        packages = with pkgs; [
          stylua
          selene
        ];
        languages.lua = {
          enable = true;
          package = pkgs.luajit;
          lsp = {
            enable = true;
            package = pkgs.lua-language-server;
          };
        };
      };
  };
}
