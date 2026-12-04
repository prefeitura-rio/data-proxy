{ ... }:
{
  profiles.provider = {
    extends = [ "backend" ];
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
        sources = [
          "provider/go.mod"
          "provider/go.sum"
          "provider/.golangci.yaml"
          "provider/devenv.nix"
          "provider/**/*.go"
        ];
      in
      {
        key = "data-proxy-provider";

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

        git-hooks.hooks = {
          tf-lint-release = utils.mkHook {
            profile = "provider";
            task = "tf:lint:release";
            files = "^provider/\\.goreleaser\\.yaml$";
          };
          tf-lint-go = utils.mkHook {
            profile = "provider";
            task = "tf:lint:go";
            files = "^provider/.*\\.(go|mod|sum|yaml)$";
          };
        };

        tasks = {
          "devenv:git-hooks:run".exec = lib.mkForce null;
          "tf:lint:release" = {
            description = "Validate the provider release configuration.";
            before = [ "devenv:enterTest" ];
            exec = "goreleaser check --config provider/.goreleaser.yaml";
          };
          "tf:lint:go" = {
            exec = "golangci-lint run ./...";
            description = "Lint, type check and check Go formatting.";
            before = [ "devenv:enterTest" ];
            cwd = "provider";
            execIfModified = sources;
          };
        };

        enterTest = ''
          cd provider
          env -u TF_ACC go test ./...
          go test -count=1 -v -run '^TestAcc[A-Z]' ./...
        '';
      };
  };
}
