# Documentation authoring

**Read this when** you write, move or publish a documentation page.

| Job | Code |
| --- | --- |
| Page order and sidebar | `docs/SUMMARY.md` |
| Diagram sources | `docs/diagrams/*.mmd` |
| Prose rules | `.vale.ini`, `STYLEGUIDE.md` |
| Workflows | `.github/workflows/docs.yaml` |

## Add a page

1. Create the Markdown file in `docs/` or in `docs/internals/`.
2. Add the file to `docs/SUMMARY.md`. mdBook ignores a page that the file omits.
3. Start the page with a "Read this when" line.
4. Run `devenv --profile docs test`.

## Write the docs

`devenv --profile docs up docs` serves the book with mdBook. The page order and the sidebar come from `docs/SUMMARY.md`, which you edit by hand. No script generates it.

Keep user guides as flat Markdown files in `docs/`. Put complex, implementation and development references under `docs/internals/`.

## Tool footnotes

Add a footnote at the first mention of an unfamiliar developer or CI tool on each page under `docs/internals/`.
The footnote contains only a link to the tool's official website. Use one label per tool on each page and the same URL throughout internals.
Do not cite common tools such as Git, Nix, Helm, Podman, ESLint or kubectl.
Do not mark runtime products. Do not place references in headings or code blocks.

## Move a page

Update `docs/SUMMARY.md` and every link to the page. Remove the old file. Do not add redirects.

## Diagrams and exports

Each diagram has one `.mmd` source file in `docs/diagrams/`. Its owner page includes the file inside a `mermaid` fence through native mdBook inclusion. Keep the diagram name in a `%%` comment on the first line of its source.

The diagrams of [Data model](database.md#data-model) describe the local databases. Start the console stack with `devenv --profile console up`. In another terminal, run `devenv --profile console tasks run docs:diagrams`. The task writes one `.mmd` file for each viewpoint in `docs/.tbls.yaml` without starting or stopping services.

Application viewpoints separate configuration, sync, engine and access tables. The catalog viewpoint contains only `signer.keys`. The diagrams omit DBOS and DuckLake internal tables.

`docs/.tbls.yaml` contains two named sections, `application` and `catalog`. Each section is a tbls[^tbls] configuration for its database connection. The generator passes each section to tbls through standard input. It creates no temporary configuration files. Commit the generated files after a schema change.

Run `devenv --profile docs tasks run docs:build:site` to build the complete bundle in `.book/html/`. mdBook writes HTML and Markdown, then Repomix[^repomix] packs the Markdown into `llms.txt`. The bundle also contains `SUMMARY.md`, the chapter Markdown and the assets. `repomix.config.json` controls the export. The preview serves the book without the Repomix export. Nothing of this goes into Git.

Keep [Roles](../roles.md) consistent with `migrations/rbac.json`. Edit `docs/SUMMARY.md` when you add a chapter. mdBook ignores Markdown pages that you omit from that file. Verify documented commands against their current profiles and tasks.

## Publish the docs

Pull requests validate documentation without publishing it. Matching merges to `main` publish `latest`. Chart releases publish versioned documentation.

Use the Docs workflow on `main` to publish manually. Leave `release_tag` empty for `latest`, or select a Helm tag for versioned documentation.
Review the target version before running the workflow. Documentation publication does not promote the chart to production.
See [Documentation publication](#documentation-publication) for deployment credentials and artifact handling.

## Documentation assets

The Mermaid scripts come from the `mdbook-mermaid` package. A task installs them in `.book/assets/`, so the preview loads nothing from the internet. devenv prints the address. The port is 18200, or the next free port when 18200 is busy.

The HCL grammar comes from the `highlightjs-terraform` flake input in `devenv.yaml`. `devenv.lock` pins its revision. Run `devenv update highlightjs-terraform` to select the newest upstream commit. `HCL_HIGHLIGHT_JS` names the script in the Nix store. The build copies it to `.book/assets/hcl-highlight.js`, so the browser loads no highlighting assets from external sites. Release builds preserve this asset across the source checkout together with the shared book configuration.

The sidebar starts with nested sections collapsed. Use the arrow beside a chapter to expand or collapse its section. The settings are in `[output.html.fold]` in `book.toml`.

## Documentation publication

The site has one folder for each chart release, such as `v3.0.1`, and the folder `latest`. A chart release replaces only its own versioned folder. The bundle contains HTML, Markdown, `SUMMARY.md` and `llms.txt`. Both publication targets preserve the other folders.

The root entry page redirects to `latest/` and provides a direct link. Its source is `.github/pages/index.html`. Publication reads that file from the workflow commit, including when the documentation bundle comes from an older release tag.

Select a documentation version through its URL, such as `/latest/` or `/v3.0.1/`, relative to the site root. Tagged documentation uses Markdown from the tag and the workflow commit's shared book configuration.

The native path filters in `docs.yaml` select documentation source and build inputs. A matching push to `main` publishes `latest`, including a push that also changes product code. Pull requests validate docs without publishing. Product CI calls `docs.yaml` only when it creates a Helm release tag, to publish that versioned folder.

The validation job builds and checks the bundle once, then uploads it as an artifact. The publishing job copies existing `gh-pages` content and replaces only the target folder with that exact artifact. It refreshes the root entry page, then publishes the complete tree with one Pages action. It runs no Nix, build or test commands.

Configure GitHub Pages to deploy from the `gh-pages` branch and its root folder `/`. The publisher uses `RELEASE_DEPLOY_KEY` because pushes with `GITHUB_TOKEN` do not trigger branch-based Pages builds. Store the key in the GitHub `release` environment. The publishing job selects that environment directly, including when product CI calls the reusable workflow. The branch contains `.nojekyll` so Pages serves the bundle without Jekyll processing.

A newer `latest` run cancels an older run for the same ref. Versioned runs use tag-specific groups without in-progress cancellation. All publishing jobs share the `docs-publish` concurrency group to serialize branch writes.

To republish `latest`, run `docs.yaml` by hand on `main` with an empty `release_tag`. Set `release_tag` to an existing Helm tag, such as `helm-v3.0.2`, to replace that versioned folder. The same publication refreshes the root entry page without deleting other versions. Start a new run after a workflow correction because old runs retain their original workflow definition.

Documentation publication does not promote the chart to production. Production promotion remains a separate operation that requires approval.

## Related pages

[Development](development.md), [Images](images.md)

[^repomix]: <https://repomix.com/>
[^tbls]: <https://github.com/k1LoW/tbls>
