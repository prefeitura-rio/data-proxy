{ pkgs, ... }:
{
  profiles.ci = {
    extends = [ "chart" ];
    module.packages = with pkgs; [
      cosign
      gh
      gnupg
      google-cloud-sdk
    ];
  };
}
