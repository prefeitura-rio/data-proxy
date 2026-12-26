{
  system ? builtins.currentSystem,
}:
let
  lock = builtins.fromJSON (builtins.readFile ../devenv.lock);
  source = lock.nodes.${lock.nodes.root.inputs.nixpkgs}.locked;
  pkgs = import (fetchTarball {
    url = "https://github.com/${source.owner}/${source.repo}/archive/${source.rev}.tar.gz";
    sha256 = source.narHash;
  }) { inherit system; };
in
{
  provider = (pkgs.callPackage ../provider/package.nix { }).binary;
  k6 = (pkgs.callPackage ../k6/package.nix { }).binary;
  console = pkgs.callPackage ../console/package.nix { };
}
