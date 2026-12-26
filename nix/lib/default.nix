{
  lib,
  pkgs,
  config,
}:
let
  inherit (import ../data.nix { inherit config; }) credentials port;

  /**
    Locate a file in the profile state directory.
  */
  stateFile = name: "${config.devenv.state}/${name}";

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
in
{
  inherit stateFile mkHook;

  /**
    Declare the lint checks of a profile. Each check is a task named <prefix>:lint:<name>.
    The task <prefix>:lint runs them all before enterTest, and one Git hook runs that task.
  */
  mkChecks =
    {
      profile,
      prefix ? profile,
      files,
      checks,
    }:
    {
      git-hooks.hooks."${prefix}-lint" = mkHook {
        inherit profile files;
        task = "${prefix}:lint";
      };

      tasks = lib.mapAttrs' (name: check: lib.nameValuePair "${prefix}:lint:${name}" check) checks // {
        "${prefix}:lint" = {
          description = "Run the ${profile} checks.";
          before = [ "devenv:enterTest" ];
          after = map (name: "${prefix}:lint:${name}") (lib.attrNames checks);
        };
      };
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

  /**
    Run one C check on a copy of the plugin sources, with the PostgreSQL server headers.
  */
  mkSourceCheck = pkgs.callPackage ./source-check.nix { };

  /**
    Push the image outputs.images.<image> to $IMAGE:$TAG, then move the latest tag to it.
  */
  mkPushTask =
    { image }:
    {
      description = "Push the ${image} image to the registry as $IMAGE:$TAG, then move the latest tag to it.";
      package = pkgs.nushell;
      exec = ''
        let layout = devenv build outputs.images.${image} | from json | get "outputs.images.${image}"
        let reference = $"($env.IMAGE):($env.TAG)"

        crane push $layout $reference
        crane tag $reference latest

        if $env.CI_OUTPUT_FILE? != null {
          crane digest $reference
          | str trim
          | $'digest=($in)(char nl)'
          | save --append $env.CI_OUTPUT_FILE
        }
      '';
    };

  /**
    Build a zstd-compressed OCI layout with busybox, CA certificates and one non-root user.
  */
  mkImage = pkgs.callPackage ./image.nix { };
}
