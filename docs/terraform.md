# Terraform provider

The `data_proxy` Terraform provider manages the configuration of Data Proxy as code. It manages the projects, the schemas, the tables, the row policies and the access policies through the PostgREST API. The provider is a Go module in `provider/`, and it uses the Terraform Plugin Framework.

The provider has four resources and eight data sources. [Resources](#resources) and [Data sources](#data-sources) describe them, and [Develop](#develop) says how to build and test it, and [Releases](#releases) says how it ships. The provider gets an access token from the identity provider with the OAuth 2.0 client credentials grant. It fetches a new token 30 seconds before the old one expires, so a long run keeps working with tokens that last 5 minutes.

## Configuration

The registry address is `<host>/<namespace>/data-proxy`, and the build sets it, so the provider has no host name. A local name has no underscore, so it's `data-proxy`. The resources are `data_proxy_*`, so each one needs `provider = data-proxy`. [Releases](#releases) says where the registry is. Each attribute has an environment variable. The provider uses the variable when the block doesn't set the attribute. An attribute in the block takes precedence over its variable, also when its value is an empty string.

| Attribute | Variable | Type | Content |
| --- | --- | --- | --- |
| `endpoint` | `DATA_PROXY_ENDPOINT` | string, required | The base address of the Data Proxy API. |
| `token_url` | `DATA_PROXY_TOKEN_URL` | string, required | The address of the token endpoint of the identity provider. |
| `client_id` | `DATA_PROXY_CLIENT_ID` | string, required | The client ID for the client credentials grant. |
| `client_secret` | `DATA_PROXY_CLIENT_SECRET` | string, required, sensitive | The client secret for the client credentials grant. Terraform hides it in the output. |
| `scopes` | `DATA_PROXY_SCOPES` | list of strings | The scopes to request with the token. The variable separates them with commas or spaces. |

A required value must come from the block or from its variable. The provider fails with one error for each value that's missing.

When it starts, the provider gets a token and calls `GET /rpc/permissions`. It fails when the identity provider refuses the secret, when the API refuses the token, or when the token lacks `read_config`. Every resource and data source reads the configuration. The database checks the write permissions, such as `create_config`, `edit_config` and `delete_config`, on each request. The error of a refused request names the permission that it needed. The [roles page](security/roles.md) lists the permissions of each role.

```hcl
terraform {
  required_providers {
    data-proxy = {
      source = "registry.example.com/example/data-proxy"
    }
  }
}

provider "data-proxy" {
  endpoint  = "https://data-proxy.example.com"
  token_url = "https://id.example.com/realms/example/protocol/openid-connect/token"
  client_id = "terraform"
  scopes    = ["openid"]
}
```

`terraform init` downloads the archive and checks the signature and the checksum. Don't write the client secret in a `.tf` file. Set `DATA_PROXY_CLIENT_SECRET`, or give it to Terraform as a variable from your secret store.

## Resources

Every resource of the provider needs `provider = data-proxy`. A refused write names the permission that it needed, such as `create_config`.


A provider credential belongs to one project. Only a `dp_platform` credential can carry the project `*`, and the provider doesn't use it. Resource project fields must match its JWT `project`. Use provider aliases with distinct credentials to manage different projects. The token uses short schema names, while resource IDs retain physical `project__schema` names.

### `data_proxy_project`

A project groups schemas. The project `default` exists already, so the resource refuses that name.

```hcl
resource "data_proxy_project" "sales" {
  provider = data-proxy
  name     = "sales"
}
```

- `name`: a lowercase letter and up to 29 lowercase letters and digits. A change replaces the project.
- `updated_at` and `updated_by`: filled by the database.

The database refuses to delete a project that has schemas, so Terraform deletes the schemas first. Import with the name: `terraform import data_proxy_project.sales sales`.

### `data_proxy_schema`

A schema has the tables of one source. The sync creates its PostgreSQL schema after the row appears.

```hcl
resource "data_proxy_schema" "orders" {
  provider            = data-proxy
  project             = data_proxy_project.sales.name
  short_name          = "orders"
  claim               = "preferred_username"
  deletion_protection = false
}
```

| Attribute | Content |
| --- | --- |
| `project` | The project. The default is `default`. A change replaces the schema. |
| `short_name` | The name inside the project. A change replaces the schema. |
| `name` | The physical name: `<project>__<short_name>`, also in `default`. Tables use it. |
| `source`, `settings`, `claim`, `encrypted` | The columns of the schema. `settings` is a JSON object, such as `jsonencode({...})`. |
| `deletion_protection` | Refuses the delete while it's `true`, which is the default. Only Terraform reads it. |

A create waits until the sync provisions the schema, for 5 minutes at most. A delete waits until the sync drops it, for 10 minutes. Set `timeouts { create = "0s" }` or `delete = "0s"` to skip the wait. A replace or a delete drops the data, so the plan shows it.

Import with the physical name. An imported schema has deletion protection.

### Names

The console and provider validate new names before sending requests. The database also constrains project names and reserves `config`. Do not assume every client restriction has a matching database constraint.

- A project name cannot be `access`, `api`, `config`, `console`, `rbac`, `dbos`, `schemas`, `syncs`, `postgrest`, `public`, `duckdb`, `rpc`, `docs` or `v1`. A web address or a PostgreSQL schema of the system uses these names.
- A schema short name has no two underscores in a row.
- `<project>__<short_name>` has at most 56 bytes. The project `default` counts with its name, so a short name in `default` has at most 47 bytes.

### `data_proxy_table`

A table that the sync copies from the source into a schema.

```hcl
resource "data_proxy_table" "orders" {
  provider = data-proxy
  name     = "sales.dataset.orders"
  schema   = data_proxy_schema.orders.name
  sort     = ["order_id"]

  rls {
    column_name = "area"
    unit_type   = "area"
  }

  rls {
    condition {
      column_name = "region_id"
      unit_type   = "region"
    }
    condition {
      column_name = "unit_id"
      unit_type   = "unit"
    }
  }
}
```

- `name` and `schema`: a change replaces the table and syncs it again.
- `strategy`: `full` (default) or `partitioned`. `n` needs `partitioned`.
- The provider no longer accepts `fallback`. Configure read `backends` through the configuration document. The provider does not manage backend registration or lists.
- `cache_ttl`: the seconds that the proxy caches an answer.
- `partitioning`: a JSON array of partition transforms. `sort`: a list of columns.
- `rls`: a row policy. The schema needs a `claim`, or the database refuses it. Policies are alternatives. Write one condition as `column_name` and `unit_type`. Write two or more conditions that all must match as `condition` blocks. The two forms don't mix, and one `condition` block is refused. The order of the blocks stays the same.

A change of `rls` replaces the policies of the table in one call, so a failure leaves the old policies. A change of the strategy, the partitioning, the sort or the policies makes the next sync rebuild the table. Import with the name.

### `data_proxy_grant`

A grant of the access policy. It lets a subject read the rows of one unit in a scope: a project, a schema or a table.

```hcl
resource "data_proxy_grant" "reader" {
  provider  = data-proxy
  scope     = "${data_proxy_schema.orders.project}.${data_proxy_schema.orders.short_name}"
  subject   = "reader@example.org"
  unit_type = "unit"
  unit_id   = "42"
}
```

The scope is `project`, `project.schema` or `project.schema.table`, inside the credential’s bound project. JWT credentials cannot manage a global scope. A grant covers its scope and what's below it. The unit `*` of type `*` stands for every row. Every attribute replaces the row.

Manage static grants only, such as the grants of service accounts. An application that registers its own grants would delete rows that it didn't write.

Import with `scope/subject/unit_type/unit_id`: `terraform import data_proxy_grant.reader default.orders/reader@example.org/unit/42`.

## Data sources

Every data source needs `provider = data-proxy` too. A read fails when the object doesn't exist or the token can't see it.

| Data source | Arguments | Content |
| --- | --- | --- |
| `data_proxy_permissions` | none | The permissions of the token, such as `read_config`. |
| `data_proxy_project` | `name` | The project row. |
| `data_proxy_schema` | `name`, or `short_name` and `project` | The schema row, with its settings and claim. `project` defaults to `default`. |
| `data_proxy_table` | `name` | The table row and its `rls` list. |
| `data_proxy_schema_health` | `name` | Whether the sync created the schema (`schema_exists`), and the `view_count`. |
| `data_proxy_table_sync_state` | `name` | Whether the sync published the table (`synced`), its `signature` and `partition_count`. |
| `data_proxy_config` | none | The configuration as a JSON `document` grouped by project, with the empty projects. |
| `data_proxy_audit` | `schema` and `limit`, both optional | The audit of the configuration: the newest changes in `entries`, newest first. The default `limit` is 100. |

The data source `data_proxy_config` replaces `data_proxy_export_config` and `data_proxy_sync_config`. Update their declarations and references together.

### Examples

Read a schema that Terraform doesn't manage, and use its physical name:

```hcl
data "data_proxy_schema" "existing" {
  provider   = data-proxy
  short_name = "orders"
}

resource "data_proxy_table" "orders" {
  provider = data-proxy
  name     = "sales.dataset.orders"
  schema   = data.data_proxy_schema.existing.name
}
```

Start from an existing environment. The export has the same shape that the console exports and `POST /rpc/current` imports:

```hcl
data "data_proxy_config" "this" {
  provider = data-proxy
}

output "projects" {
  value = keys(jsondecode(data.data_proxy_config.this.document).projects)
}
```

Wait for a schema in a later step of a pipeline:

```hcl
data "data_proxy_schema_health" "orders" {
  provider = data-proxy
  name     = "default__orders"
}

output "ready" {
  value = data.data_proxy_schema_health.orders.schema_exists
}
```

## Develop

The provider is a Go module in `provider/`. This section says how to build, run and test it.

### Build and test

Build all five release archives with Nix from the repository root:

```bash
PROVIDER_VERSION=0.0.0 \
TERRAFORM_REGISTRY_HOST=registry.example.com \
TERRAFORM_REGISTRY_NAMESPACE=example \
devenv --profile provider build outputs.provider
```

The output contains ZIPs for Linux and macOS on amd64 and arm64, Windows on amd64, and a SHA256SUMS manifest.
The build sets the version and registry address in every binary. Signing runs outside Nix so the key never enters the store.

For direct Go commands, use the provider shell and enter `provider/`. The module has its own `go.mod`, so the commands don't build the rest of the repository.

```bash
devenv --profile provider shell
cd provider
go build ./...
go vet ./...
go test ./...
```

### Automated checks

The workflow `provider.yaml` follows provider code and configuration, shared backend inputs, Nix configuration and its own automation. Markdown-only provider changes do not start it. Its checks job runs `devenv --profile provider test`, including lint, unit tests and acceptance tests against local services. Shared backend inputs include sync source, seed fixtures, SQL templates, migrations, authentication fixtures and container definitions.

Provider-only changes do not start product CI or publish images. Check jobs use read-only repository permissions and no signing or registry credentials. Acceptance tests initialize fresh local databases with the current schema. They do not change deployed databases. Release preparation and publication do not start the test backend. Product CI never calls the provider workflow or chooses its version.

After main-branch checks pass, the workflow automatically prepares and publishes provider releases without an approval gate. Cocogitto chooses versions from provider commits. Product CI never chooses a provider version. Provider versions and Helm chart versions have separate release cycles.

### Local development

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

3. Run `terraform validate` or `terraform plan` in a folder with a configuration that uses the provider. Don't run `terraform init` for this provider. Terraform prints a warning that says the override is active.

The `direct {}` block keeps the normal download for every other provider. Build the binary again after each change. Terraform loads the new binary on the next command. To use the file only in one shell, set `TF_CLI_CONFIG_FILE` to its path. Remove the block when you want the registry version again.

#### Acceptance tests

An acceptance test runs the provider through Terraform against a real API. It's a `TestAcc` function in `provider/internal/provider/`. It runs only when `TF_ACC` is set, so `go test ./...` compiles it and skips it.

```bash
devenv --profile provider test
```

That profile starts the console stack: PostgreSQL, SeaweedFS, Keycloak, PostgREST and the console. It sets `TF_ACC=1` and the `DATA_PROXY_*` variables. The provider calls the local PostgREST. It gets its token from the local Keycloak with the test client `terraform`. That client has `role: "dp_admin"`, `project: "default"` and `schemas: ["*"]`. The stack uses native Nix processes and needs no container runtime. See the [test stack](dev/tests.md#the-test-stack).

To run one test, start the console stack and set the variables yourself. PostgREST listens on port 13000 and Keycloak on port 18180 when the ports are free. Run `go test` in the `provider` shell, because the tests call OpenTofu.

```bash
devenv --profile console up -d
devenv processes wait
export TF_ACC=1 DATA_PROXY_ENDPOINT=http://127.0.0.1:13000 DATA_PROXY_CLIENT_ID=terraform DATA_PROXY_CLIENT_SECRET=test-secret
export DATA_PROXY_TOKEN_URL=http://localhost:18180/realms/dev/protocol/openid-connect/token
devenv --profile provider shell -- go -C provider test -count=1 -run TestAccPermissionsDataSource ./...
```

A new acceptance test uses the helpers in `provider_test.go`. Give `testAccPreCheck` to `PreCheck` and `testAccProviderFactories` to `ProtoV6ProviderFactories`. Name each object with `testAccName`, which returns `tfacc` and 10 random letters and digits. Register `testAccCleanup` for each object, so a failed step leaves no row behind. Register a parent before its children, because the cleanups run in reverse order.

The client `terraform` manages the default project. Tests that create their own project use `terraform_project`, bound to `tfaccproject`. The stack runs no sync worker, so a schema never gets provisioned. Set `timeouts { create = "0s" }` on a schema to skip the wait. The schema `test` is provisioned at start, so use it for an access policy.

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

| Variable | Where | Content |
| --- | --- | --- |
| `TERRAFORM_REGISTRY_HOST` | GitHub repository variable | The registry host that the provider reports in its address. |
| `TERRAFORM_REGISTRY_NAMESPACE` | GitHub repository variable | The namespace in provider addresses and registry paths. |
| `TERRAFORM_REGISTRY_BUCKET` | GitHub repository variable | The bucket that stores public registry documents. |
| `GCP_WORKLOAD_IDENTITY_PROVIDER`, `GCP_SERVICE_ACCOUNT` | GitHub repository variables | The identity that writes the bucket. |
| `GPG_PRIVATE_KEY`, `GPG_PASSPHRASE` | GitHub secrets | The existing checksum signing key and passphrase. |
| `RELEASE_DEPLOY_KEY` | GitHub `release` environment secret | The SSH deploy key that can push release commits to `main` and create provider tags. |
| `ingress.registry.bucket` | Chart value | The bucket behind the registry routes. An empty value adds no route. |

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

A bad release needs a new version. Merge a provider fix and let the workflow select that version. Preserve published tags and artifacts. If GitHub publication succeeds but registry publication fails, rerun only the registry command from a trusted checkout. Install `gh` and `gcloud` on the recovery host. Provide Google Cloud credentials, `GITHUB_REPOSITORY`, `GITHUB_SERVER_URL`, the registry variables, `GNUPGHOME` and `GPG_FINGERPRINT`. The keyring must contain the existing public signing key. Never rebuild and overwrite a published version to repair registry metadata.

```bash
devenv --profile ci shell -- .github/workflows/scripts/publish-provider-registry.nu
```

Keep the existing signing key while historical versions depend on it. Key rotation needs a separate plan for those signatures.


## Range grants

Use `range` instead of `unit_id` for a numeric or temporal interval. Endpoints are strings, so Terraform does not round precise values.

```hcl
resource "data_proxy_grant" "accounts" {
  provider  = data-proxy
  scope     = "sales.orders"
  subject   = "ana"
  unit_type = "account"
  range = {
    type   = "number"
    lower  = "1"
    upper  = "1000"
    bounds = "[)"
  }
}
```

The table's row rule still maps its column to `unit_type`. Set exactly one of `unit_id` and `range`. Either endpoint can be absent, but not both. Supported types are `number`, `date`, `timestamp` and `timestamptz`. Bounds default to `[]`. See [range grants](security/ranges.md) for precision, timezones and compatibility rules.

Every range attribute replaces the grant when it changes. Existing exact grants retain their four-part IDs and import syntax. Range IDs use an opaque `range:` prefix with an encoded grant. Use that computed ID for imports. Import and refresh preserve endpoint strings and boundary flags.
