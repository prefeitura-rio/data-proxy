{ lib, config }:
let
  inherit (import ./data.nix { inherit config; }) credentials port;

  /**
    Locate a file in the profile state directory.
  */
  stateFile = name: "${config.devenv.state}/${name}";
in
{
  inherit stateFile;

  /**
    Run a component task from a Git hook.
  */
  mkHook =
    {
      profile,
      task,
      files,
    }:
    {
      enable = true;
      name = task;
      entry = "devenv --profile ${profile} tasks run ${task}";
      language = "system";
      pass_filenames = false;
      priority = 0;
      inherit files;
    };

  /**
    Create a non-restarting process with quoted arguments.
  */
  mkProcess =
    {
      command,
      env ? { },
    }:
    {
      exec = "exec ${lib.escapeShellArgs command}";
      env = lib.mapAttrs (_: toString) env;
      restart.on = "never";
    };

  /**
    Build arguments for a disposable host-networked Podman container.
  */
  podmanRun =
    {
      name,
      image,
      env ? { },
      args ? [ ],
      command ? [ ],
    }:
    [
      "podman"
      "run"
      "--rm"
      "--replace"
      "--network=host"
      "--name"
      name
    ]
    ++ lib.mapAttrsToList (key: value: "--env=${key}=${toString value}") env
    ++ args
    ++ [ image ]
    ++ command;

  /**
    Name the devenv task of a process.
  */
  processTask = name: "devenv:processes:${name}";

  /**
    Create readiness probes with shared retry settings.
  */
  probes =
    let
      mkProbe =
        ready:
        ready
        // {
          period = 1;
          failure_threshold = 1200;
        };
    in
    {
      /**
        Probe an HTTP endpoint.
      */
      http =
        {
          port,
          path ? "/",
          host ? "127.0.0.1",
        }:
        mkProbe { http.get = { inherit port path host; }; };

      /**
        Probe a command's exit status.
      */
      command = command: mkProbe { exec = lib.escapeShellArgs command; };
    };

  /**
    Isolate test container names by profile state path.
  */
  container =
    name:
    "data-proxy-test-${name}-${
      builtins.substring 0 8 (builtins.hashString "sha256" config.devenv.state)
    }";

  /**
    Declare a managed file in the profile state directory.
  */
  fileEntry = name: content: {
    ${lib.removePrefix "${config.devenv.root}/" (stateFile name)} = content;
  };

  /**
    Build a local PostgreSQL connection URL.
  */
  postgresUrl =
    {
      database,
      user ? credentials.postgres.user,
      password ? credentials.postgres.password,
      serverPort ? port "pg" "main",
    }:
    "postgresql://${user}:${password}@127.0.0.1:${toString serverPort}/${database}";
}
