{
  dockerTools,
  busybox,
  runCommand,
  skopeo,
}:
{
  name,
  uid,
  user,
  packages ? [ ],
  rootCommands ? "",
  config ? { },
}:
let
  image = dockerTools.streamLayeredImage {
    inherit name;
    tag = "latest";

    contents = packages ++ [
      busybox
      dockerTools.caCertificates
      dockerTools.usrBinEnv
      (dockerTools.fakeNss.override {
        extraPasswdLines = [ "${user}:x:${toString uid}:${toString uid}::/home/${user}:/bin/sh" ];
        extraGroupLines = [ "${user}:x:${toString uid}:" ];
      })
    ];

    fakeRootCommands = ''
      mkdir -p home/${user} tmp
      chown ${toString uid}:${toString uid} home/${user}
      chmod 1777 tmp
      ${rootCommands}
    '';

    config = {
      User = toString uid;
      Env = [
        "PATH=/bin"
        "HOME=/home/${user}"
        "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
      ];
      Labels = {
        "org.opencontainers.image.title" = name;
        "org.opencontainers.image.source" = "https://github.com/prefeitura-rio/data-proxy";
      };
    }
    // config;
  };
in
runCommand "${name}-oci" { nativeBuildInputs = [ skopeo ]; } ''
  ${image} | skopeo --insecure-policy --tmpdir "$TMPDIR" copy --format oci --dest-compress-format zstd --dest-force-compress-format docker-archive:/dev/stdin oci:$out:latest
''
