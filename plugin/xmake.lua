set_project("pg_data_proxy")

rule("postgres.sdk")
    on_load("modules.postgres.load")
    before_build("modules.postgres.before_build")
    after_build("modules.postgres.after_build")
    after_clean("modules.postgres.after_clean")
rule_end()

target("pg_data_proxy")
    set_kind("shared")
    set_prefixname("")
    add_rules("postgres.sdk")
    add_cflags("-fvisibility=hidden", {force = true})
    add_files("src/pg_data_proxy.c", "src/predicates.c", "src/ordering.c", "src/aggregates.c", "src/wire.c", "src/options.c")
    add_headerfiles("src/**.h")
    before_build("modules.postgres.require_source")
    after_build("modules.postgres.build_bitcode")
    on_install("modules.postgres.install")
    after_clean("modules.postgres.clean")
target_end()

task("verify")
    set_category("plugin")
    on_run("modules.checks.verify")
    set_menu {
        usage = "xmake verify [options]",
        description = "Run all read-only C checks.",
    }
task_end()
