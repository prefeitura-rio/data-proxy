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
See [publication internals](images.md#documentation-publication) for deployment credentials and artifact handling.

## Related pages

[Development](development.md), [Images](images.md)

[^repomix]: <https://repomix.com/>
[^tbls]: <https://github.com/k1LoW/tbls>
