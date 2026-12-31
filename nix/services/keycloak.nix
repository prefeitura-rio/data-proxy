{
  lib,
  pkgs,
  config,
  data,
  utils,
  ...
}:
let
  stateDir = utils.stateFile "kc";
  browserOrigin = if config.processes ? gateway then data.urls.console else "http://data-proxy.local";
  realm = pkgs.runCommandWith {
    name = "realm";
    derivationArgs = {
      realBuilder = lib.getExe pkgs.nushell;
      args = [
        "--no-config-file"
        "--commands"
        ''
          mkdir $env.out
          open ${../../k3d/values/keycloak.yaml}
          | get realm.configFile
          | str replace --all 'http://data-proxy.local' '${browserOrigin}'
          | save $"($env.out)/dev-realm.json"
        ''
      ];
    };
  } "";
in
{
  tasks."kc:init" = {
    description = "Initialize a clean native Keycloak realm.";
    status = "${lib.getExe pkgs.curl} --fail --silent --output /dev/null ${lib.escapeShellArg "${data.urls.issuer}/.well-known/openid-configuration"}";
    before = [ (utils.processTask "kc") ];
    exec = ''
      umask 077

      rm -rf -- ${lib.escapeShellArg stateDir}
      mkdir -p ${lib.escapeShellArg "${stateDir}/data/import"}
      cp -r --no-preserve=mode ${pkgs.keycloak}/conf ${lib.escapeShellArg "${stateDir}/conf"}

      for directory in lib providers themes; do
        ln -s ${pkgs.keycloak}/"$directory" ${lib.escapeShellArg stateDir}/"$directory"
      done

      install -m 600 ${realm}/dev-realm.json ${lib.escapeShellArg "${stateDir}/data/import/dev-realm.json"}
    '';
  };

  processes.kc =
    utils.mkProcess {
      command = [
        "${pkgs.keycloak}/bin/kc.sh"
        "start"
        "--optimized"
        "--http-enabled=true"
        "--http-host=127.0.0.1"
        "--cache=local"
        "--import-realm"
        "--http-port=${toString (data.port "kc" "main")}"
        "--hostname=${data.urls.kc}"
      ];
      env = {
        KC_HOME_DIR = stateDir;
        KC_CONF_DIR = "${stateDir}/conf";
        KC_BOOTSTRAP_ADMIN_USERNAME = "admin";
        KC_BOOTSTRAP_ADMIN_PASSWORD = "admin";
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
