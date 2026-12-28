# Production deploys

**Read this when** you approve a production deploy or roll one back.

| Job | Code |
| --- | --- |
| Workflow | `.github/workflows/promote.yaml` |
| Chart commands | `scripts/chart.nu` |
| Chart package | `chart/Chart.yaml` |

> **Watch out**
> - Production runs one chart version that a person approves. Staging follows every release.
> - A chart major version needs extra steps. Read the major version section first.


Staging deploys every release in its version range. Production runs one chart version that a person approves.

## How a plugin change arrives

A plugin change reaches production in one CI run on `main`. The run tests the plugin, pushes the plugin images, builds the PostgreSQL image from the tested core image, and releases the chart. [Plugin development](plugin-build.md#ci-and-release) describes each step and the rollback.

## Build the chart package

The chart profile exposes two outputs: `chart`, a Helm-compatible OCI layout, and `images.jobs`, the jobs container image.
CI builds the chart artifact after it pins the images and sets the release version.

```bash
devenv --profile chart build outputs.chart outputs.images.jobs
```

The chart output contains `oci-layout`, `index.json` and the artifact blobs, plus `data-proxy-<version>.tgz` for the GitHub release.
The package includes the vendored SeaweedFS dependency.
The release script uses `oras copy --from-oci-layout`[^oras] to publish the artifact without repackaging it.
Consumers continue to use `helm pull` and `helm install` with the registry's `oci://` URL.

## How the versions move

- The staging HelmRelease follows the range `4.x`, so Flux deploys each new chart of that major version within five minutes. Staging serves `https://staging.proxy.dados.rio`.
- The production HelmRelease follows the chart tag `prod` in `ghcr.io/prefeitura-rio/charts/data-proxy`. The tag points to one version, and production stays on it until the tag moves. Production serves `https://proxy.dados.rio`.

For example, staging runs version 4.0.5. CI then releases versions 4.1.0 and 4.2.0, and staging runs the last one. Production still runs 4.0.5. After an approval, production runs version 4.2.0. Each chart has every change before it. Version 4.2.0 includes version 4.1.0.

## When the chart crosses a major version

A range stops at the next major version. A breaking change makes CI release version 5.0.0, and the range `4.x` skips that chart. Staging stays on the last 4.x chart.

The Promote run does not know the range. It offers the newest chart, so it offers version 5.0.0 while staging still runs a 4.x chart. Production has no range, so an approval moves it to the new major.

Staging runs the new major only after someone raises the range in the infra repository and applies the change. Do that before you approve, because the check in step 2 of the next section needs staging on the version that you promote.

## Approve a deploy

The workflow `promote.yaml` runs after each CI run on `main`. It compares the newest chart with the version of the tag `prod`. When they differ, it starts the job `Promote to production` in the environment `production`, and the job waits for a reviewer. The job name shows the version that production runs and the version to promote.

1. Open the run in GitHub Actions and choose Review deployments.
2. Check that staging runs the version that you promote and is healthy. The HelmRelease `data-proxy` in the namespace `data-proxy` reports the chart version. A `GET` of `https://staging.proxy.dados.rio/health` without a token answers `200` while the service is healthy.
3. Approve. The job moves the tag `prod` and writes `prod: 4.0.5 to 4.2.0` in its summary.
4. Flux deploys the chart to production within five minutes.

Each new Promote run cancels the previous run, including a run that waits for review. Only the newest run remains active. The promotion command refuses an automatic promotion when a newer chart exists.

## Rollback or choose a version

> **What can go wrong**
> - A new Promote run cancels a rollback that waits for review. Approve the rollback before the next merge.
> - Staging is not healthy when you approve. Check `/health` on staging first.
> - An automatic promotion refuses to run when a newer chart exists.

Start `promote.yaml` by hand with the input `version`, such as `4.0.5`. The job needs the same approval. A rollback leaves staging alone. The next Promote run cancels a rollback that waits, even when production already runs the newest chart. Approve the rollback before the next merge, or start it again.

## Commands

| `PROMOTE_ACTION` | Work |
| --- | --- |
| `next` | Writes the version to promote, the version of production and whether they differ. |
| `promote` | Moves the tag `prod` to a released version. `VERSION` selects the chart. `LATEST_ONLY=true` skips an old version. |

Run the script through `PROMOTE_ACTION=<action> devenv --profile ci shell -- nu --no-config-file .github/workflows/scripts/promote.nu`[^nushell][^devenv].

## Settings

The reviewers are in the GitHub settings of the repository, under Environments and `production`. The infra repository defines both HelmReleases in `data-proxy/modules/k8s/release.tf`. The staging one has the range in the field `version`. The production one reads the tag with an `OCIRepository` whose `ref.tag` is `prod`. The hosts are in `data-proxy/modules/gcp/main.tf`.

[^devenv]: <https://devenv.sh/>
[^nushell]: <https://www.nushell.sh/>
[^oras]: <https://oras.land/>

## Related pages

[Chart](chart.md), [Images](images.md)
