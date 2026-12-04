{
  pkgs,
  config,
  data,
  utils,
  ...
}:
let
  container = utils.container "kc";
  containerfile = ../../Containerfile.kc;
  version = builtins.substring 0 12 (builtins.hashFile "sha256" containerfile);
  image = "localhost/data-proxy-test-kc:${version}";
  browserOrigin = if config.processes ? gateway then data.urls.console else "http://data-proxy.local";
  realm =
    pkgs.runCommand "realm" { }
      "${pkgs.writers.writeNu "realm" ''
        mkdir $env.out
        open ${../../k3d/values/keycloak.yaml}
        | get realm.configFile
        | str replace --all 'http://data-proxy.local' '${browserOrigin}'
        | save $"($env.out)/dev-realm.json"
      ''}";
in
{
  tasks."kc:build:image" = {
    description = "Build the Keycloak test image, with the server build done once. The tag is the hash of the Containerfile, so an existing image is current.";
    status = "podman image exists ${image}";
    exec = "podman build --file ${containerfile} --tag ${image} ${pkgs.emptyDirectory}";
    before = [ (utils.processTask "kc") ];
  };

  processes.kc =
    utils.mkProcess {
      command = utils.podmanRun {
        name = container;
        inherit image;
        env = {
          KC_BOOTSTRAP_ADMIN_USERNAME = "admin";
          KC_BOOTSTRAP_ADMIN_PASSWORD = "admin";
        };
        args = [
          "--volume"
          "${realm}:/opt/keycloak/data/import:ro,z"
        ];
        command = [
          "start"
          "--optimized"
          "--http-enabled=true"
          "--cache=local"
          "--import-realm"
          "--http-port=${toString (data.port "kc" "main")}"
          "--hostname=${data.urls.kc}"
        ];
      };
    }
    // {
      ports.main.allocate = 18180;
      ready = utils.probes.http {
        port = data.port "kc" "main";
        path = "/realms/dev/.well-known/openid-configuration";
      };
    };
}
