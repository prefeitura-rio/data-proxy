{ pkgs, ... }:
{
  profiles.ci = {
    extends = [ "chart" ];
    module =
      { config, ... }:
      {
        packages = with pkgs; [
          cosign
          gh
          gnupg
          go
          go-containerregistry
          nix-update
          nodejs_24
          (pnpm_11.override { nodejs = nodejs_24; })
          python314
          uv
        ];

        tasks."ci:update" = {
          description = "Refresh dependency lockfiles and application content hashes.";
          cwd = config.devenv.root;
          package = pkgs.nushell;
          exec = ''
            use lib.nu checked

            checked 'Update Nix inputs' devenv update
            checked 'Update Python dependencies' uv lock --project sync --upgrade
            checked 'Update console dependencies' pnpm --dir console/ui update
            checked 'Update notebook dependencies' pnpm --dir console/notebooks update

            for module in [provider k6/runner] {
              checked $'Update Go dependencies in ($module)' go -C $module get -u ./...
              checked $'Tidy Go dependencies in ($module)' go -C $module mod tidy
            }

            for package in [provider k6 console.ui console.notebooks] {
              checked $'Refresh hashes for ($package)' nix-update -f nix/update.nix $package --version=skip --no-src
            }
          '';
        };
      };
  };
}
