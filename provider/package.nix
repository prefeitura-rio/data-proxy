{
  lib,
  buildGoModule,
  runCommand,
  zip,
}:
let
  version = builtins.getEnv "PROVIDER_VERSION";
  registryHost = builtins.getEnv "TERRAFORM_REGISTRY_HOST";
  registryNamespace = builtins.getEnv "TERRAFORM_REGISTRY_NAMESPACE";

  platforms = [
    {
      os = "linux";
      arch = "amd64";
    }
    {
      os = "linux";
      arch = "arm64";
    }
    {
      os = "darwin";
      arch = "amd64";
    }
    {
      os = "darwin";
      arch = "arm64";
    }
    {
      os = "windows";
      arch = "amd64";
    }
  ];

  provider = buildGoModule {
    pname = "terraform-provider-data-proxy";
    inherit version;
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./go.mod
        ./go.sum
        ./main.go
        ./internal
      ];
    };
    vendorHash = "sha256-l5tq4gj64RSkAFgpCzg5gxHC2EvcqCpngcSh9atzC1Y=";
    subPackages = [ "." ];
    env.CGO_ENABLED = "0";
    doCheck = false;
    dontStrip = true;
    ldflags = [
      "-s"
      "-w"
      "-X main.version=${version}"
      "-X main.address=${registryHost}/${registryNamespace}/data-proxy"
    ];
  };

  archive =
    platform:
    let
      extension = lib.optionalString (platform.os == "windows") ".exe";
      binary = provider.overrideAttrs (old: {
        env = old.env // {
          GOOS = platform.os;
          GOARCH = platform.arch;
        };
        postInstall = ''
          target="$out/bin/${platform.os}_${platform.arch}"
          if [ -d "$target" ]; then
            mv "$target"/* "$out/bin/"
            rmdir "$target"
          fi
        '';
      });
    in
    ''
      cp ${binary}/bin/data-proxy${extension} terraform-provider-data-proxy_v${version}${extension}
      chmod 755 terraform-provider-data-proxy_v${version}${extension}
      touch -t 198001010000 terraform-provider-data-proxy_v${version}${extension}
      zip -X -j $out/data-proxy_${version}_${platform.os}_${platform.arch}.zip terraform-provider-data-proxy_v${version}${extension}
      rm terraform-provider-data-proxy_v${version}${extension}
    '';
in
runCommand "data-proxy-provider-${version}"
  {
    nativeBuildInputs = [ zip ];
    passthru.binary = provider;
  }
  ''
    mkdir -p $out
    ${lib.concatMapStringsSep "\n" archive platforms}
    cd $out
    sha256sum *.zip > data-proxy_${version}_SHA256SUMS
  ''
