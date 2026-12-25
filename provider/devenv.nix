{ ... }:
{
  profiles.provider = {
    extends = [ "base" ];
    module =
      {
        config,
        data,
        lib,
        pkgs,
        utils,
        ...
      }:
      let
        checks = utils.mkChecks {
          profile = "provider";
          files = "^provider/.*\\.(go|mod|sum|yaml)$";
          checks = {
            release = {
              description = "Validate the provider release configuration.";
              exec = "goreleaser check --config provider/.goreleaser.yaml";
            };
            go = {
              description = "Lint, type check and check Go formatting.";
              exec = "golangci-lint run ./...";
              cwd = "provider";
              execIfModified = [
                "provider/go.mod"
                "provider/go.sum"
                "provider/.golangci.yaml"
                "provider/**/*.go"
              ];
            };
          };
        };
      in
      {
        imports = [ ../nix/services/backend.nix ];

        env = {
          CGO_ENABLED = "0";
          GOROOT = "${pkgs.go}/share/go/";
          GOPATH = "${config.devenv.state}/go";
          GOMODCACHE = "${config.devenv.root}/.devenv/cache/go-mod";
          GOCACHE = "${config.devenv.root}/.devenv/cache/go-build";
          GOLANGCI_LINT_CACHE = "${config.devenv.root}/.devenv/cache/golangci-lint";
          GOTOOLCHAIN = "local";
          TF_ACC = "1";
          TF_ACC_TERRAFORM_PATH = lib.getExe pkgs.opentofu;
          TF_ACC_PROVIDER_HOST = "registry.opentofu.org";
          DATA_PROXY_ENDPOINT = data.urls.pgrest;
          DATA_PROXY_TOKEN_URL = "${data.urls.issuer}/protocol/openid-connect/token";
          DATA_PROXY_CLIENT_ID = "terraform";
          DATA_PROXY_CLIENT_SECRET = "test-secret";
        };

        packages = with pkgs; [
          go
          opentofu
          golangci-lint
          gnupg
          goreleaser
          cocogitto
        ];

        inherit (checks) git-hooks tasks;

        enterTest = ''
          cd provider
          env -u TF_ACC go test ./...
          go test -count=1 -v -run '^TestAcc[A-Z]' ./...
        '';
      };
  };
}
