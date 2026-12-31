{
  callPackage,
  nodejs_24,
  pnpm_11,
}:
let
  pnpm = pnpm_11.override { nodejs = nodejs_24; };
  ui = callPackage ./ui/package.nix { inherit pnpm; };
  notebooks = callPackage ./notebooks/package.nix { inherit pnpm; };

in
{
  inherit ui notebooks;
}
