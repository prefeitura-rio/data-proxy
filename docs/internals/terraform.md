# Terraform provider development

**Read this when** you change the provider, a resource or a data source.

| Job | Code |
| --- | --- |
| Entry point | `provider/main.go` |
| Provider and resources | `provider/internal/provider/` |
| API client | `provider/internal/client/` |

> **Watch out**
> - Keep transport, domain and Terraform code apart. The client knows no Terraform types.


The provider is a Go module in `provider/` and uses the Terraform Plugin Framework.
See the [provider reference](../terraform.md) for configuration, resources and data sources.

## Connection field mapping

Terraform resources and data sources expose `connection_name`. The API and configuration documents use `connection`.
The Plugin Framework reserves the root name `connection` for Terraform connection settings. Map this field explicitly in schema models.

## Runtime behavior

The provider authenticates with the OAuth 2.0 client credentials grant.
It requests a new token 30 seconds before expiry, so long Terraform runs can continue with short-lived tokens.
On startup, it gets a token and calls `GET /rpc/permissions`. This call requires `read_config`.
The database checks write permissions on each resource request.

## Name validation

The console and provider validate new names before sending requests. The database also constrains project names and reserves `config`. Do not assume every client restriction has a matching database constraint.

## Build and test

Build all five release archives with Nix from the repository root:

```bash
PROVIDER_VERSION=0.0.0 \
TERRAFORM_REGISTRY_HOST=registry.example.com \
TERRAFORM_REGISTRY_NAMESPACE=example \
devenv --profile provider build outputs.provider
```

The output contains ZIP archives for Linux and macOS on amd64 and arm64, Windows on amd64, and a SHA256SUMS manifest.
The build sets the version and registry address in every binary. Signing runs outside Nix so the key never enters the store.

For direct Go commands, use the provider shell and enter `provider/`. The module has its own `go.mod`, so the commands do not build the rest of the repository.

```bash
devenv --profile provider shell
cd provider
go build ./...
go vet ./...
go test ./...
```

## Automated checks

The workflow `provider.yaml` follows provider code and configuration, shared backend inputs, Nix configuration and its own automation. Markdown-only provider changes do not start it. Its checks job runs `devenv --profile provider test`[^devenv], including lint, unit tests and acceptance tests against local services. Shared backend inputs include sync source, seed fixtures, SQL templates, migrations, authentication fixtures and container definitions.

Provider-only changes do not start product CI or publish images. Check jobs use read-only repository permissions and no signing or registry credentials. Acceptance tests initialize fresh local databases with the current schema. They do not change deployed databases. Release preparation and publication do not start the test backend. Product CI never calls the provider workflow or chooses its version.

After main-branch checks pass, the workflow automatically prepares and publishes provider releases without an approval gate. Cocogitto[^cocogitto] chooses versions from provider commits. Product CI never chooses a provider version. Provider versions and Helm chart versions have separate release cycles.

## Local development

Terraform downloads a provider from the registry. To test your local binary, add a `dev_overrides` block to the command-line configuration file `~/.terraformrc`. The block tells Terraform to load the provider from a folder on your machine.

1. Build the binary with the name that Terraform expects. `provider/bin/` is in `.gitignore`.

   ```bash
   cd provider
   go build -o bin/terraform-provider-data-proxy .
   ```

2. Add the block to `~/.terraformrc`. Write the absolute path of `provider/bin` in your clone.

   ```hcl
   provider_installation {
     dev_overrides {
       "registry.example.com/example/data-proxy" = "/home/you/data-proxy/provider/bin"
     }
     direct {}
   }
   ```

3. Run `terraform validate` or `terraform plan` in a folder with a configuration that uses the provider. Do not run `terraform init` for this provider. Terraform prints a warning that says the override is active.

The `direct {}` block keeps the normal download for every other provider. Build the binary again after each change. Terraform loads the new binary on the next command. To use the file only in one shell, set `TF_CLI_CONFIG_FILE` to its path. Remove the block when you want the registry version again.

### Acceptance tests

An acceptance test runs the provider through Terraform against a real API. It is a `TestAcc` function in `provider/internal/provider/`. It runs only with `TF_ACC`, so `go test ./...` compiles it and skips it.

```bash
devenv --profile provider test
```

The provider profile starts PostgreSQL, SeaweedFS, Keycloak and PostgREST. It sets `TF_ACC=1` and the `DATA_PROXY_*` variables. The provider calls the local PostgREST.

It gets its token from the local Keycloak with the test client `terraform`. That client has `role: "dp_admin"`, `project: "default"` and `schemas: ["*"]`. The stack uses native Nix processes and needs no container runtime.

See the [test stack](tests.md#the-test-stack).

To run one test, start the console stack and set the variables yourself. PostgREST listens on port 13000 and Keycloak on port 18180 when the ports are free. Run `go test` in the `provider` shell, because the tests call OpenTofu.

```bash
devenv --profile console up -d
devenv processes wait
export TF_ACC=1 DATA_PROXY_ENDPOINT=http://127.0.0.1:13000 DATA_PROXY_CLIENT_ID=terraform DATA_PROXY_CLIENT_SECRET=test-secret
export DATA_PROXY_TOKEN_URL=http://localhost:18180/realms/dev/protocol/openid-connect/token
devenv --profile provider shell -- go -C provider test -count=1 -run TestAccPermissionsDataSource ./...
```

A new acceptance test uses the helpers in `provider_test.go`. Give `testAccPreCheck` to `PreCheck` and `testAccProviderFactories` to `ProtoV6ProviderFactories`. Name each object with `testAccName`, which returns `tfacc` and 10 random letters and digits. Register `testAccCleanup` for each object, so a failed step leaves no row behind. Register a parent before its children, because the cleanups run in reverse order.

The client `terraform` manages the default project. Tests that create their own project use `terraform_project`, bound to `tfaccproject`. Set `timeouts { create = "0s" }` on a schema to skip asynchronous provisioning waits. Setup provisions the `test` schema, so use it for an access policy.

## Releases

Cocogitto manages provider versions, changelogs and standard `vX.Y.Z` tags. Nix builds the release archives through `outputs.provider`.
The release script signs the checksums with GPG and publishes the assets with `gh`. Chart releases retain independent `helm-vX.Y.Z` tags.
Registry commands use host-provided `gh` and `gcloud`, outside the provider package set.

### Automatic releases

Merge provider changes through a pull request. The workflow runs provider checks and then uses `cog bump --package v --auto` to select a release.

- `feat` commits select a minor version.
- `fix` commits select a patch version.
- Breaking changes follow Cocogitto's native rules, including its pre-1.0 behavior.
- Non-breaking `refactor`, `docs`, `chore` and `test` commits do not trigger a release.

Cocogitto considers provider history only. A product feature cannot trigger a provider release. The workflow finishes without publication when no provider commit requires a release.

### How publication works

1. `provider.yaml` runs checks for provider changes on `main`. Manual runs on `main` use the same checks and release procedure.
2. Preparation requires the tested commit at the head of `main`. Cocogitto selects the next version from provider commits.
3. Cocogitto updates `provider/CHANGELOG.md` and creates the release commit and `vX.Y.Z` tag. Only the changelog can differ from the tested commit.
4. Preparation pushes the commit and tag atomically. It never rebases onto untested changes or publishes historical tag aliases.
5. Publication checks that the tagged commit belongs to reviewed main history before evaluating Nix. The release script requires the registry configuration.
6. `publish-provider-release.nu` builds `outputs.provider`, signs the checksum manifest and publishes the GitHub Release with `gh`.
7. `publish-provider-registry.nu` generates static registry documents from actual published assets and uploads them to the bucket.

Provider runs on `main` execute serially. Preparation and publication select the GitHub `release` environment to access deployment and signing credentials. Keep reviewer approval disabled on that environment to retain automatic publication. Provider publication never starts a product release.

Each ZIP has the name `data-proxy_<version>_<os>_<arch>.zip` and contains `terraform-provider-data-proxy_v<version>` (`.exe` on Windows).
The checksum file is `data-proxy_<version>_SHA256SUMS`, and its detached signature adds `.sig`. Historical releases retain their original names and URLs.

`provider/package.nix` pins Go dependencies with `vendorHash`. After a Go dependency update, rebuild once and copy the expected hash from the mismatch diagnostic.

### The registry

The registry contains static JSON files, as the [registry protocol](https://developer.hashicorp.com/terraform/internet-documentation/provider-registry-protocol) describes. The ingress sends `/.well-known/terraform.json` and `/v1/providers/` to its public bucket. Archives remain in GitHub Releases. The publisher reads all release pages and supports both tag formats. It advertises provider archives with signed checksums.

| Variable                                                | Where                               | Content                                                                              |
| ------------------------------------------------------- | ----------------------------------- | ------------------------------------------------------------------------------------ |
| `TERRAFORM_REGISTRY_HOST`                               | GitHub repository variable          | The registry host that the provider reports in its address.                          |
| `TERRAFORM_REGISTRY_NAMESPACE`                          | GitHub repository variable          | The namespace in provider addresses and registry paths.                              |
| `TERRAFORM_REGISTRY_BUCKET`                             | GitHub repository variable          | The bucket that stores public registry documents.                                    |
| `GCP_WORKLOAD_IDENTITY_PROVIDER`, `GCP_SERVICE_ACCOUNT` | GitHub repository variables         | The identity that writes the bucket.                                                 |
| `GPG_PRIVATE_KEY`, `GPG_PASSPHRASE`                     | GitHub secrets                      | The existing checksum signing key and passphrase.                                    |
| `RELEASE_DEPLOY_KEY`                                    | GitHub `release` environment secret | The SSH deploy key that can push release commits to `main` and create provider tags. |
| `ingress.registry.bucket`                               | Chart value                         | The bucket behind the registry routes. An empty value adds no route.                 |

Terraform and OpenTofu require signed checksums for registry providers. The GPG import action loads the signing key and supplies its fingerprint.
The registry publisher exports that public key. The release script passes the passphrase to GPG through standard input.
The action removes the imported key and stops the agent after the job.

### Configure the registry

1. Create a GPG signing key and store its private key and passphrase in the two GitHub secrets.
2. Configure `terraform_registry` in the infra repository and apply that module to create the bucket and workload identity.
3. Configure `terraform_registry_enabled` in the Kubernetes module and apply it to add the ingress routes.
4. Set the repository variables from the module outputs. Provider publication remains disabled while `TERRAFORM_REGISTRY_HOST` is empty.

The route needs a chart version with `ingress.registry`. Staging receives the chart first, and production requires approval.

### Recover publication

If main advances during preparation, select **Run workflow** for **Provider** on `main`. The new run checks the current commit before release preparation.

If preparation succeeds but GitHub publication fails before it creates a release, rerun only the failed jobs. Publication uses the exact tag from preparation.

If publication code needs a correction, start the current **Provider** workflow on `main` instead of rerunning the old workflow definition. Set `release_tag` to the existing unpublished tag, such as `v0.3.0`. Leave it empty for normal automatic version selection.

Recovery validates the version and main ancestry, then requires the tag's provider files to match the tested commit. It creates no commit or tag and never moves an existing tag. The publisher selects the tag explicitly and rejects versions that already exist in GitHub Releases.

A bad release needs a new version. Merge a provider fix and let the workflow select that version. Preserve published tags and artifacts.

If GitHub publication succeeds but registry publication fails, rerun only the registry command from a trusted checkout. Install `gh` and `gcloud` on the recovery host. Provide Google Cloud credentials, `GITHUB_REPOSITORY`, `GITHUB_SERVER_URL`, the registry variables, `GNUPGHOME` and `GPG_FINGERPRINT`.

The keyring must contain the existing public signing key. Never rebuild and overwrite a published version to repair registry metadata.

```bash
devenv --profile ci shell -- .github/workflows/scripts/publish-provider-registry.nu
```

Keep the existing signing key while historical versions depend on it. Key rotation needs a separate plan for those signatures.

[^cocogitto]: <https://docs.cocogitto.io/>
[^devenv]: <https://devenv.sh/>

## Related pages

[Chart](chart.md), [Development](development.md)
