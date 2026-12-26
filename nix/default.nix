{ inputs, ... }:
{
  imports = [ (inputs.import-tree ./profiles) ];
}
