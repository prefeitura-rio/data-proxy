{
  lib,
  pkgs,
  inputs,
  ...
}:
{
  profiles.docs = {
    extends = [ "base" ];
    module =
      {
        config,
        data,
        utils,
        ...
      }:
      let
        hclHighlight = pkgs.runCommand "hcl-highlight.js" { } ''
          {
            printf '(function () {\n'
            cat ${inputs.highlightjs-terraform}/terraform.js
            cat <<'JS'
          hljs.registerLanguage("hcl", module.exports.definer);
          document.querySelectorAll("code.language-hcl").forEach(function (block) {
            hljs.highlightBlock(block);
          });
          })();
          JS
          } > "$out"
        '';
        checks = utils.mkChecks {
          profile = "docs";
          files = "^(\\.vale/.*|\\.vale\\.ini|docs/.*|README\\.md|AGENTS\\.md|STYLEGUIDE\\.md|book\\.toml|lychee\\.toml|repomix\\.config\\.json)$";
          checks = {
            prose = {
              description = "Check documentation prose with Vale.";
              exec = ''
                vale sync --no-exit
                vale docs README.md AGENTS.md STYLEGUIDE.md
              '';
              execIfModified = [
                ".vale.ini"
                ".vale/styles/DataProxy/*.yml"
                ".vale/styles/config/vocabularies/data-proxy/*.txt"
                "README.md"
                "AGENTS.md"
                "STYLEGUIDE.md"
                "docs/**/*.js"
                "docs/**/*.json"
                "docs/**/*.md"
                "docs/**/*.mmd"
                "docs/**/*.nix"
                "docs/**/*.yaml"
              ];
            };
            book = {
              description = "Build the book and check file and heading links with Lychee.";
              after = [ "docs:build:site" ];
              exec = lib.getExe (
                pkgs.writeShellApplication {
                  name = "docs-lint-book";
                  runtimeInputs = with pkgs; [ lychee ];
                  text = ''
                    lychee --config lychee.toml --root-dir "$PWD/.book/html" .book/html
                    lychee --config lychee.toml README.md AGENTS.md STYLEGUIDE.md
                  '';
                }
              );
            };
          };
        };
      in
      {
        packages = with pkgs; [
          vale
          mdbook
          mdbook-mermaid
          lychee
          repomix
        ];

        git-hooks.hooks = checks.git-hooks.hooks // {
          vale = {
            enable = true;
            name = "vale";
            entry = toString (
              pkgs.writeShellScript "vale-hook" ''
                ${lib.getExe pkgs.vale} sync --no-exit && exec ${lib.getExe pkgs.vale} --no-exit "$@"
              ''
            );
            files = "^(sync/src/.*\\.py|scripts/.*\\.nu|chart/files/scripts/.*\\.nu)$";
            require_serial = true;
          };
        };

        env.HCL_HIGHLIGHT_JS = "${hclHighlight}";

        processes.docs = lib.mkIf (!config.devenv.isTesting) (
          utils.mkProcess {
            command = [
              "mdbook"
              "serve"
              "--hostname"
              "127.0.0.1"
              "--port"
              (toString (data.port "docs" "main"))
            ];
          }
          // {
            cwd = config.devenv.root;
            ports.main.allocate = 18200;
            ready = utils.probes.http { port = data.port "docs" "main"; };
          }
        );

        tasks = checks.tasks // {
          "docs:build:highlight" = {
            description = "Install the pinned HCL highlighting script.";
            before = lib.optional (!config.devenv.isTesting) (utils.processTask "docs");
            exec = ''
              mkdir --parents .book/assets
              install --mode=0644 "$HCL_HIGHLIGHT_JS" .book/assets/hcl-highlight.js
            '';
          };
          "docs:build:mermaid" = {
            description = "Install the Mermaid scripts for the book.";
            before = lib.optional (!config.devenv.isTesting) (utils.processTask "docs");
            exec = lib.getExe (
              pkgs.writeShellApplication {
                name = "docs-build-mermaid";
                runtimeInputs = with pkgs; [ mdbook-mermaid ];
                text = ''
                  mkdir --parents .book/assets
                  cp book.toml .book/assets/book.toml
                  mdbook-mermaid install .book/assets
                  rm .book/assets/book.toml
                '';
              }
            );
          };
          "docs:build:site" = {
            description = "Build the HTML, Markdown and llms.txt bundle in .book/html.";
            after = [
              "docs:build:mermaid"
              "docs:build:highlight"
            ];
            exec = lib.getExe (
              pkgs.writeShellApplication {
                name = "docs-build-site";
                runtimeInputs = with pkgs; [
                  mdbook
                  repomix
                ];
                text = ''
                  rm --recursive --force .book/html .book/markdown
                  mdbook build
                  cp docs/SUMMARY.md .book/markdown/SUMMARY.md
                  repomix .book/markdown --config repomix.config.json --output .book/html/llms.txt --quiet
                  cp --recursive .book/markdown/. .book/html/
                  rm --force .book/html/404.html .book/html/devenv.nix
                '';
              }
            );
          };
        };
      };
  };
}
