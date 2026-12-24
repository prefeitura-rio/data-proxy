{
  lib,
  pkgs,
  data,
  utils,
  ...
}:
let
  stateDir = utils.stateFile "bigquery";
  restPort = data.port "bigquery" "rest";
  grpcPort = data.port "bigquery" "grpc";
  tlsPort = data.port "bigquery" "main";
  certificate = "${stateDir}/localhost.crt";
  key = "${stateDir}/localhost.key";
  bundle = "${stateDir}/ca-bundle.crt";
  credentials = pkgs.writeText "bigquery-adc.json" (
    builtins.toJSON {
      type = "authorized_user";
      client_id = "emulator";
      client_secret = "emulator";
      refresh_token = "emulator";
      token_uri = "https://oauth2.googleapis.com/token";
    }
  );

  emulator = pkgs.bigquery-emulator.overrideAttrs (old: {
    preBuild = (old.preBuild or "") + ''
      chmod -R u+w vendor
      patch -p1 --fuzz=0 < ${./emulator.patch}
    '';
  });
  seedConfig = pkgs.writeText "bigquery-seed-config.json" (
    builtins.toJSON (builtins.fromTOML (builtins.readFile ../../../sync/config/seed.toml))
  );
  seed = "${stateDir}/seed.yaml";
  nginxConfig = pkgs.replaceVars ./nginx.conf {
    state_dir = stateDir;
    tls_port = toString tlsPort;
    grpc_port = toString grpcPort;
    rest_port = toString restPort;
    inherit certificate key;
  };
  server = pkgs.writeShellApplication {
    name = "bigquery";
    excludeShellChecks = [ "SC2329" ];
    text = ''
      emulator_pid=
      nginx_pid=
      cleanup() {
        trap - EXIT INT TERM
        for pid in "$emulator_pid" "$nginx_pid"; do
          if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
        done
        for pid in "$emulator_pid" "$nginx_pid"; do
          if [ -n "$pid" ]; then wait "$pid" 2>/dev/null || true; fi
        done
      }
      trap cleanup EXIT
      trap 'exit 130' INT
      trap 'exit 143' TERM
      ${lib.getExe emulator} --host=127.0.0.1 --project=test \
        --data-from-yaml=${lib.escapeShellArg seed} \
        --port=${toString restPort} --grpc-port=${toString grpcPort} &
      emulator_pid=$!
      ${lib.getExe pkgs.nginx} -p ${lib.escapeShellArg stateDir} -c ${nginxConfig} &
      nginx_pid=$!
      status=0
      wait -n "$emulator_pid" "$nginx_pid" || status=$?
      if [ "$status" -eq 0 ]; then status=1; fi
      exit "$status"
    '';
  };
in
{
  packages = [ emulator ];
  env = {
    BIGQUERY_EMULATOR_PORT = toString tlsPort;
    BIGQUERY_EMULATOR_HOST = "https://localhost:${toString tlsPort}";
    BIGQUERY_EMULATOR_GRPC_ENDPOINT = "localhost:${toString tlsPort}";
    GOOGLE_APPLICATION_CREDENTIALS = "${stateDir}/key.json";
    GRPC_DEFAULT_SSL_ROOTS_FILE_PATH = bundle;
    REQUESTS_CA_BUNDLE = bundle;
    SSL_CERT_FILE = bundle;
  };

  tasks."bigquery:init" = {
    description = "Create private local BigQuery TLS credentials.";
    before = [ "bigquery:seed" ];
    exec = lib.getExe (
      pkgs.writeShellApplication {
        name = "bigquery-init";
        text = ''
          umask 077
          mkdir -p ${lib.escapeShellArg stateDir}
          chmod 700 ${lib.escapeShellArg stateDir}
          names_valid=true
          for name in localhost bigquery.googleapis.com bigquerystorage.googleapis.com oauth2.googleapis.com; do
            if ! ${lib.getExe pkgs.openssl} verify -CAfile ${lib.escapeShellArg certificate} -verify_hostname "$name" ${lib.escapeShellArg certificate} >/dev/null 2>&1; then
              names_valid=false
              break
            fi
          done
          if [ "$names_valid" != true ] || [ ! -s ${lib.escapeShellArg key} ] || ! ${lib.getExe pkgs.openssl} x509 -checkend 86400 -noout -in ${lib.escapeShellArg certificate} 2>/dev/null; then
            ${lib.getExe pkgs.openssl} req -x509 -newkey rsa:2048 -nodes \
              -keyout ${lib.escapeShellArg key} -out ${lib.escapeShellArg certificate} \
              -days 3650 -subj /CN=localhost \
              -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1,DNS:bigquery.googleapis.com,DNS:bigquerystorage.googleapis.com,DNS:bigquerystorage.mtls.googleapis.com,DNS:oauth2.googleapis.com'
          fi
          cat ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt ${lib.escapeShellArg certificate} > ${lib.escapeShellArg bundle}
          install -m 600 ${credentials} ${lib.escapeShellArg "${stateDir}/key.json"}
        '';
      }
    );
  };

  tasks."bigquery:seed" = {
    description = "Generate local BigQuery fixtures from seed.toml.";
    before = [ (utils.processTask "bigquery") ];
    exec = ''
      umask 077
      ${lib.getExe pkgs.python3} ${./seed.py} ${seedConfig} ${lib.escapeShellArg seed}
    '';
  };

  tasks."bigquery:load" = {
    description = "Seed the load table in 10000-row SQL batches.";
    exec = ''
      ${lib.getExe pkgs.python3} ${./seed.py} ${seedConfig} ${lib.escapeShellArg seed} \
        https://localhost:${toString tlsPort} ${lib.escapeShellArg bundle}
    '';
  };

  processes.bigquery =
    utils.mkProcess {
      command = [ (lib.getExe server) ];
      env.TZ = "UTC";
    }
    // {
      ports.main.allocate = 19061;
      ports.rest.allocate = 19050;
      ports.grpc.allocate = 19060;
      ready = utils.probes.command [
        (lib.getExe pkgs.curl)
        "--fail"
        "--silent"
        "--output"
        "/dev/null"
        "--cacert"
        certificate
        "https://localhost:${toString tlsPort}/bigquery/v2/projects/test/datasets"
      ];
    };
}
