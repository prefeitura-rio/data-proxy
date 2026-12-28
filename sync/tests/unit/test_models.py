from collections.abc import Mapping, Sequence
from typing import ClassVar, Final

import pytest
from hypothesis import given
from hypothesis import strategies as st
from pydantic import ValidationError

from sync.models import (
    AttributeMapping,
    BackendConfig,
    DuckLakePartition,
    DuckLakePartitionTransform,
    DuckLakeTableConfig,
    DumpResult,
    DumpStatus,
    DumpTask,
    FullTable,
    PartitionChange,
    PartitionedTable,
    PartitionedTablePlan,
    ProjectConfig,
    RlsRule,
    SchemaConfig,
    SyncConfig,
    SyncPlan,
    SyncScope,
)
from sync.settings import settings
from sync.sources.connections import Connection
from sync.sources.partitions import (
    AllSelection,
)
from sync.sources.registry import sources
from tests.fixtures.types import NoFallbackSource
from tests.helpers.state import partition
from tests.strategies import (
    identifiers,
)


class TestTableConfiguration:
    def test_names_the_scratch_file_after_the_schema_and_the_table(self) -> None:
        """The scratch Parquet file of a table lives under the run bucket, the schema and the short name."""
        table = FullTable(
            name="p.d.events", resolved_schema="app", resolved_connection="test"
        )

        task = table.to_task("run-1", "bucket", "tmp", [AllSelection()])

        assert (table.table_name, task.bucket_path) == (
            "events",
            "s3://bucket/tmp/app/events/data.parquet",
        )

    def test_rejects_unknown_table_fields(self) -> None:
        """Unknown fields must not silently change the requested configuration."""
        with pytest.raises(ValidationError, match="unexpected"):
            FullTable.model_validate({"name": "p.d.events", "unexpected": True})

    def test_read_backends_do_not_change_the_ingestion_signature(self) -> None:
        """A read backend change needs publication, not another extraction."""
        first = PartitionedTable(name="p.d.events")
        second = PartitionedTable(
            name="p.d.events", backends=[BackendConfig(backend="crm")]
        )
        assert first.config_signature_fields() == second.config_signature_fields()

    def test_rejects_table_level_encryption(self) -> None:
        """Require encryption to be configured on the schema."""
        with pytest.raises(ValueError, match="schema scope"):
            FullTable(
                name="p.d.events",
                ducklake=DuckLakeTableConfig(encrypted=True),
            )


class TestSchemaConfiguration:
    @given(
        schema=identifiers, table=st.from_regex("p\\.[a-z]+\\.[a-z]+", fullmatch=True)
    )
    def test_stamps_table_schema_from_config_key(self, schema: str, table: str) -> None:
        """Stamp each table with its containing schema."""
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        schema: SchemaConfig(
                            connection="test", tables=[FullTable(name=table)]
                        )
                    }
                )
            }
        )
        task = config.tables[0].to_task("run", "bucket", "tmp", [AllSelection()])
        assert task.target_schema == f"default__{schema}"
        assert task.connection == "test"

    @pytest.mark.parametrize(
        "document", [{}, {"connection": ""}, {"source": {"type": "bigquery"}}]
    )
    def test_requires_a_connection_without_a_source_alias(
        self, document: object
    ) -> None:
        """Require the named connection and reject the old source document."""
        with pytest.raises(ValidationError):
            SchemaConfig.model_validate(document)

    def test_read_backends_do_not_need_ingestion_fallback_support(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Read backends do not depend on ingestion helper metadata."""
        monkeypatch.setitem(sources.sources, "no-fallback", NoFallbackSource())
        monkeypatch.setitem(
            settings.connections, "no-fallback", Connection(type="no-fallback")
        )
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        "app": SchemaConfig(
                            connection="no-fallback",
                            tables=[
                                PartitionedTable(
                                    name="p.d.events",
                                    backends=[BackendConfig(backend="crm")],
                                )
                            ],
                        )
                    }
                )
            }
        )
        assert config.tables[0].resolved_connection == "no-fallback"
        assert config.tables[0].backends[0].backend == "crm"

    def test_rejects_an_unknown_schema_source(self) -> None:
        """Reject a schema source absent from the ingestion registry."""
        with pytest.raises(ValueError, match="unknown connection: missing"):
            SyncConfig(
                projects={
                    "default": ProjectConfig(
                        schemas={
                            "app": SchemaConfig(
                                connection="missing",
                                tables=[FullTable(name="p.d.events")],
                            )
                        }
                    )
                }
            )

    def test_includes_the_resolved_connection_in_a_table_signature(self) -> None:
        """Invalidate sync state when an adapter changes."""
        table = FullTable(name="p.d.events", resolved_connection="test")
        changed = table.model_copy(update={"resolved_connection": "other"})

        assert table.config_signature_fields() != changed.config_signature_fields()

    def test_rejects_duplicate_destination_table_names(self) -> None:
        """Reject source tables that would replace the same destination view."""
        with pytest.raises(ValueError, match="Duplicate destination table names"):
            SyncConfig(
                projects={
                    "default": ProjectConfig(
                        schemas={
                            "app": SchemaConfig(
                                connection="test",
                                tables=[
                                    FullTable(name="p.one.users"),
                                    FullTable(name="p.two.users"),
                                ],
                            )
                        }
                    )
                }
            )

    def test_rejects_duplicate_table_names(self) -> None:
        """Reject the same source table in two schemas."""
        with pytest.raises(ValueError, match="Duplicate"):
            SyncConfig(
                projects={
                    "default": ProjectConfig(
                        schemas={
                            "one": SchemaConfig(
                                connection="test", tables=[FullTable(name="p.d.t")]
                            ),
                            "two": SchemaConfig(
                                connection="test", tables=[FullTable(name="p.d.t")]
                            ),
                        }
                    )
                }
            )

    def test_rejects_rls_without_schema_claim(self) -> None:
        """Reject RLS tables without an identity claim."""
        with pytest.raises(ValueError, match="no claim"):
            SyncConfig(
                projects={
                    "default": ProjectConfig(
                        schemas={
                            "one": SchemaConfig(
                                connection="test",
                                tables=[
                                    FullTable(
                                        name="p.d.t",
                                        rls=[
                                            RlsRule(
                                                conditions=[
                                                    AttributeMapping(
                                                        column="unit_id",
                                                        attribute="unit",
                                                    )
                                                ]
                                            )
                                        ],
                                    )
                                ],
                            )
                        }
                    )
                }
            )


class TestSyncScope:
    """A sync scope picks the tables that one run plans."""

    CONFIG: ClassVar[SyncConfig] = SyncConfig(
        projects={
            "default": ProjectConfig(
                schemas={
                    "one": SchemaConfig(
                        connection="test",
                        tables=[
                            FullTable(name="p.d.first"),
                            FullTable(name="p.d.second"),
                        ],
                    ),
                    "two": SchemaConfig(
                        connection="test", tables=[FullTable(name="p.d.third")]
                    ),
                }
            )
        }
    )

    @pytest.mark.parametrize(
        ("scope", "expected"),
        [
            pytest.param(
                SyncScope(),
                ["default__one.first", "default__one.second", "default__two.third"],
                id="empty-scope-picks-everything",
            ),
            pytest.param(
                SyncScope(schemas=["default__one"]),
                ["default__one.first", "default__one.second"],
                id="one-schema",
            ),
            pytest.param(
                SyncScope(tables=["default__one.second"]),
                ["default__one.second"],
                id="one-table",
            ),
            pytest.param(
                SyncScope(schemas=["default__two"], tables=["default__one.first"]),
                ["default__one.first", "default__two.third"],
                id="a-schema-and-a-table-of-another-schema",
            ),
            pytest.param(
                SyncScope(tables=["default__one.third"]),
                [],
                id="a-table-of-another-schema-only",
            ),
            pytest.param(SyncScope(schemas=["missing"]), [], id="unknown-schema"),
        ],
    )
    def test_keeps_only_the_tables_in_scope(
        self, scope: SyncScope, expected: list[str]
    ) -> None:
        """Keep the picked tables, and drop a schema that has none left."""
        scoped = self.CONFIG.scoped(scope)

        assert [
            f"{table.resolved_schema}.{table.table_name}" for table in scoped.tables
        ] == expected
        assert all(schema.tables for schema in scoped.schemas.values())


class TestTaskResults:
    @pytest.mark.parametrize(
        ("update", "same_id"),
        [
            pytest.param({}, True, id="same-run-and-path"),
            pytest.param({"run_id": "other"}, False, id="new-run"),
            pytest.param({"bucket_path": "s3://b/other"}, False, id="new-path"),
        ],
    )
    def test_task_id_depends_on_run_and_path(
        self, update: dict[str, str], same_id: bool
    ) -> None:
        """Keep the task ID stable for a run and path and change it otherwise."""
        first = DumpTask(
            run_id="run",
            table="p.d.t",
            connection="test",
            target_schema="d",
            bucket_path="s3://b/t",
            selections=[AllSelection()],
        )
        second = first.model_copy(update=update)
        assert (first.task_id == second.task_id) is same_id


class TestPlanValidation:
    def test_rejects_add_partition_without_current_partition(self) -> None:
        """Reject an add partition absent from the current manifest."""
        with pytest.raises(ValueError, match="Add/update partitions"):
            PartitionedTablePlan(
                table_signature="s",
                full_rebuild=False,
                current_partitions={},
                changes={
                    "1": PartitionChange(
                        kind="add",
                        partition_id="1",
                        path="path",
                        current=partition("1"),
                    )
                },
            )

    def test_rejects_mismatched_sync_plan_paths(self) -> None:
        """Reject signatures and paths with different table keys."""
        with pytest.raises(ValueError, match="signatures"):
            SyncPlan(schema_name="d", signatures={"p.d.t": "s"}, paths={})

    def test_rejects_empty_sync_plan_path(self) -> None:
        """Reject a sync plan with an empty path list."""
        with pytest.raises(ValueError, match="non-empty paths"):
            SyncPlan(schema_name="d", signatures={"p.d.t": "s"}, paths={"p.d.t": []})

    def test_rejects_ordinary_and_partitioned_plan_for_one_table(self) -> None:
        """Reject ordinary and partitioned plans for the same table."""
        partitioned = PartitionedTablePlan(
            table_signature="s",
            full_rebuild=False,
            current_partitions={},
            changes={},
        )
        with pytest.raises(ValueError, match="ordinary and partitioned"):
            SyncPlan(
                schema_name="d",
                signatures={"p.d.t": "s"},
                paths={"p.d.t": ["path"]},
                partitioned_tables={"p.d.t": partitioned},
            )

    def test_rejects_removed_partition_in_current_manifest(self) -> None:
        """Reject a partition marked as both current and removed."""
        physical = partition("0")
        with pytest.raises(ValueError, match="Removed partitions"):
            PartitionedTablePlan(
                table_signature="s",
                full_rebuild=False,
                current_partitions={"0": physical},
                changes={
                    "0": PartitionChange(
                        kind="remove",
                        partition_id="0",
                        previous=physical,
                    )
                },
            )


class TestDuckLakeConfigValidators:
    """The DuckLake settings of a table refuse a combination that DuckLake would refuse later."""

    def test_a_bucket_transform_needs_its_count(self) -> None:
        """Say why the partition is wrong."""
        with pytest.raises(ValidationError, match="require buckets"):
            DuckLakePartition(column="cpf", transform=DuckLakePartitionTransform.BUCKET)

    @pytest.mark.parametrize(
        "transform",
        [
            DuckLakePartitionTransform.IDENTITY,
            DuckLakePartitionTransform.YEAR,
            DuckLakePartitionTransform.MONTH,
            DuckLakePartitionTransform.DAY,
            DuckLakePartitionTransform.HOUR,
        ],
    )
    def test_no_other_transform_takes_a_count(
        self, transform: DuckLakePartitionTransform
    ) -> None:
        """Refuse a bucket count on a transform that has none."""
        with pytest.raises(
            ValidationError, match="Only bucket partition transforms accept buckets"
        ):
            DuckLakePartition(column="cpf", transform=transform, buckets=4)

    def test_a_bucket_transform_with_its_count_is_valid(self) -> None:
        """Accept the one valid shape of a bucket."""
        partition = DuckLakePartition(
            column="cpf", transform=DuckLakePartitionTransform.BUCKET, buckets=4
        )

        assert partition.buckets == 4

    def test_a_sort_that_is_empty_is_refused_and_a_missing_sort_is_not(self) -> None:
        """Tell an empty list, which is a mistake, from no sort."""
        assert DuckLakeTableConfig().sort is None
        with pytest.raises(ValidationError, match="at least one column"):
            DuckLakeTableConfig(sort=[])


class TestDumpResult:
    """A dump result says which files failed, and a failure must name at least one."""

    def test_a_failure_without_a_failed_path_is_refused(self) -> None:
        """Stop a failure that the publish step could not skip."""
        with pytest.raises(ValidationError, match="must have failed paths"):
            DumpResult(status=DumpStatus.FAILURE)

    def test_a_failure_with_its_paths_and_a_success_with_none_are_valid(self) -> None:
        """Accept the two shapes that the dump workflow returns."""
        assert DumpResult(
            status=DumpStatus.FAILURE, failed_paths=["s3://b/t"]
        ).failed_paths == ["s3://b/t"]
        assert DumpResult().failed_paths == []


class TestTableSignatureFields:
    """The fields of a signature are what a change of the configuration must resync."""

    def test_includes_the_named_connection(self) -> None:
        """Resync a table when its connection changes."""
        plain = FullTable(name="p.d.t", resolved_connection="first")
        configured = FullTable(name="p.d.t", resolved_connection="second")

        assert plain.config_signature_fields()["connection"] == "first"
        assert configured.config_signature_fields()["connection"] == "second"

    def test_leaves_the_rules_out_when_there_are_none_and_includes_them_otherwise(
        self,
    ) -> None:
        """Resync a table when its row rules change."""
        without = FullTable(name="p.d.t")
        with_rule = FullTable(
            name="p.d.t",
            rls=[RlsRule(conditions=[AttributeMapping(column="cpf", attribute="cpf")])],
        )

        assert without.config_signature_fields()["rls"] is None
        assert with_rule.config_signature_fields()["rls"] == [
            {"conditions": [{"column": "cpf", "attribute": "cpf"}]}
        ]


class TestProjectConfig:
    """Configuration documents group schemas by project."""

    def test_project_document_keeps_physical_names_and_signatures(self) -> None:
        """Empty projects create no schema, and grouping does not change table signatures."""
        body = {
            "connection": "test",
            "tables": [{"name": "p.d.orders", "strategy": "full"}],
        }
        grouped = SyncConfig.model_validate(
            {
                "projects": {
                    "sales": {"schemas": {"orders": body}},
                    "empty": {"schemas": {}},
                }
            }
        )
        assert set(grouped.schemas) == {"sales__orders"}
        assert grouped.tables[0].resolved_schema == "sales__orders"
        assert grouped.tables[0].name == "p.d.orders"

    @pytest.mark.parametrize(
        "document",
        [
            pytest.param({"schemas": {}}, id="flat-document"),
            pytest.param({"projects": {}, "schemas": {}}, id="mixed-document"),
            pytest.param({}, id="missing-projects"),
        ],
    )
    def test_requires_a_project_document(self, document: dict[str, object]) -> None:
        with pytest.raises(ValidationError, match=r"projects|schemas"):
            SyncConfig.model_validate(document)

    @pytest.mark.parametrize(
        "projects", [None, [], {"sales": None}, {"sales": {"schemas": []}}]
    )
    def test_malformed_projects_cannot_become_an_empty_configuration(
        self, projects: object
    ) -> None:
        """An invalid document must not schedule deletion of existing data."""
        with pytest.raises(ValidationError):
            SyncConfig.model_validate({"projects": projects})


class TestAttributeMapping:
    def test_rejects_an_empty_attribute(self) -> None:
        with pytest.raises(ValidationError, match="attribute"):
            AttributeMapping(column="unit_id", attribute="")


class TestRlsConfiguration:
    def test_rule_order_changes_the_signature(
        self,
    ) -> None:
        """Signatures contain the ordered conditions of every rule."""
        one = {
            "conditions": [
                {"column": "a", "attribute": "x"},
                {"column": "b", "attribute": "y"},
            ]
        }
        two = {"conditions": [{"column": "c", "attribute": "z"}]}

        def signature(rls: Sequence[Mapping[str, object]]) -> object:
            table = FullTable.model_validate(
                {"name": "p.d.people", "resolved_connection": "test", "rls": list(rls)}
            )

            return table.config_signature_fields()["rls"]

        assert signature([one, two]) != signature([two, one])
        assert signature([two]) == [two]

    @pytest.mark.parametrize(
        "rule",
        [
            pytest.param({"conditions": []}, id="a-group-with-no-condition"),
            pytest.param({"conditions": "a"}, id="a-group-that-is-not-a-list"),
            pytest.param(
                {"column": "a", "attribute": "x", "group": 1}, id="a-group-number"
            ),
            pytest.param(
                {"conditions": [{"column": "a", "attribute": "x", "conditions": []}]},
                id="a-group-inside-a-group",
            ),
        ],
    )
    def test_refuses_a_rule_without_a_list_of_conditions(
        self, rule: dict[str, object]
    ) -> None:
        """Keep the shape small: a list of one condition or more, and no number."""
        with pytest.raises(
            ValueError, match=r"rls|conditions|group|Extra|at least|list"
        ):
            FullTable.model_validate(
                {"name": "p.d.people", "resolved_connection": "test", "rls": [rule]}
            )


HOSTILE_NAME: Final = (
    "sub', true); END; $$ LANGUAGE plpgsql; "
    "CREATE TABLE IF NOT EXISTS public.poc01_marker AS SELECT current_user AS who; "
    "CREATE OR REPLACE FUNCTION pg_temp.poc01_swallow() RETURNS SETOF record AS $$ "
    "BEGIN PERFORM current_setting('x"
)


class TestSimpleNames:
    """Configured claim names must fit the request setting mechanism."""

    @pytest.mark.parametrize(
        "name",
        [
            pytest.param("sub", id="lower-case"),
            pytest.param("preferred_username", id="underscore"),
            pytest.param("_cpf2", id="leading-underscore-and-digit"),
            pytest.param("Unit", id="upper-case"),
        ],
    )
    def test_accepts_a_plain_word(self, name: str) -> None:
        """Keep every name that postgrest.pre_request() turns into a setting."""
        assert SchemaConfig(connection="test", claim=name).claim == name
        assert AttributeMapping(column="c", attribute=name).attribute == name

    @pytest.mark.parametrize(
        "name",
        [
            pytest.param(HOSTILE_NAME, id="the-payload-of-the-report"),
            pytest.param("a'b", id="quote"),
            pytest.param("allowed-origins", id="hyphen"),
            pytest.param("a.b", id="dot"),
            pytest.param("a b", id="space"),
            pytest.param("1st", id="leading-digit"),
            pytest.param("", id="empty"),
            pytest.param("sub\n", id="trailing-newline"),
        ],
    )
    def test_refuses_any_other_text(self, name: str) -> None:
        """Reject claim keys that the request setting filter cannot export."""
        with pytest.raises(ValidationError, match="should match pattern"):
            SchemaConfig(connection="test", claim=name)


@pytest.mark.parametrize("label", ["geo-zone", "área responsável", "tax'id"])
def test_attribute_is_nonempty_data(label: str) -> None:
    assert AttributeMapping(column="cpf", attribute=label).attribute == label


def test_attribute_cannot_be_empty() -> None:
    with pytest.raises(ValidationError, match="at least 1 character"):
        AttributeMapping(column="cpf", attribute="")


def test_reads_attribute_row_mapping() -> None:
    mapping = AttributeMapping.model_validate(
        {"column": "region_id", "attribute": "region"}
    )
    assert mapping.model_dump() == {"column": "region_id", "attribute": "region"}


def test_removed_mapping_key_is_not_an_alias() -> None:
    with pytest.raises(ValidationError):
        AttributeMapping.model_validate({"column": "region_id", "unit_type": "region"})
