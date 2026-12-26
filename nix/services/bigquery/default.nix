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
  seed = "${stateDir}/seed.yaml";

  emulator = pkgs.bigquery-emulator.overrideAttrs (old: {
    preBuild = (old.preBuild or "") + ''
      chmod -R u+w vendor
      patch -p1 --fuzz=0 < ${./emulator.patch}
    '';
  });

  credentials = pkgs.writeText "bigquery-adc.json" (
    builtins.toJSON {
      type = "authorized_user";
      client_id = "emulator";
      client_secret = "emulator";
      refresh_token = "emulator";
      token_uri = "https://oauth2.googleapis.com/token";
    }
  );

  seedConfig = pkgs.writeText "bigquery-seed-config.json" (
    builtins.toJSON (fromTOML (builtins.readFile ../../../sync/config/seed.toml))
  );

  nginxConfig = pkgs.replaceVars ./nginx.conf {
    state_dir = stateDir;
    tls_port = toString tlsPort;
    grpc_port = toString grpcPort;
    rest_port = toString restPort;
    inherit certificate key;
  };

  server = pkgs.writeShellApplication {
    name = "bigquery";
    runtimeInputs = [
      emulator
      pkgs.nginx
      pkgs.nushell
      pkgs.util-linux
    ];
    runtimeEnv = {
      STATE_DIR = stateDir;
      SEED = seed;
      NGINX_CONFIG = nginxConfig;
      REST_PORT = toString restPort;
      GRPC_PORT = toString grpcPort;
    };
    text = "exec nu --no-config-file ${./server.nu}";
  };

  tls = pkgs.writeShellApplication {
    name = "bigquery-tls";
    runtimeInputs = [
      pkgs.nushell
      pkgs.openssl
    ];
    runtimeEnv = {
      STATE_DIR = stateDir;
      CERTIFICATE = certificate;
      KEY = key;
      BUNDLE = bundle;
      CREDENTIALS = credentials;
      SYSTEM_CA_BUNDLE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    };
    text = "exec nu --no-config-file ${./tls.nu}";
  };

  seeder = "${lib.getExe pkgs.python3} ${./seed.py}";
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

  tasks = {
    "bigquery:init" = {
      description = "Create private local BigQuery TLS credentials.";
      before = [ "bigquery:seed" ];
      exec = lib.getExe tls;
    };

    "bigquery:seed" = {
      description = "Generate local BigQuery fixtures from seed.toml.";
      before = [ (utils.processTask "bigquery") ];
      exec = "umask 077; ${seeder} fixtures ${seedConfig} ${lib.escapeShellArg seed}";
    };

    "bigquery:load" = {
      description = "Seed the load table in 10000-row SQL batches.";
      exec = "${seeder} load ${seedConfig} https://localhost:${toString tlsPort} ${lib.escapeShellArg bundle}";
    };
  };

  processes.bigquery =
    utils.mkProcess {
      command = [ (lib.getExe server) ];
      env.TZ = "UTC";
    }
    // {
      ports = {
        main.allocate = 19061;
        rest.allocate = 19050;
        grpc.allocate = 19060;
      };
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
