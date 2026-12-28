package provider_test

import (
	"context"
	"data-proxy/internal/client"
	"data-proxy/internal/provider"
	"encoding/json"
	"fmt"
	"testing"

	"github.com/hashicorp/terraform-plugin-framework/datasource"
	"github.com/hashicorp/terraform-plugin-framework/tfsdk"
	"github.com/hashicorp/terraform-plugin-framework/types"
	"github.com/hashicorp/terraform-plugin-go/tftypes"
	acc "github.com/hashicorp/terraform-plugin-testing/helper/resource"
)

func TestProjectDataSource(t *testing.T) {
	t.Parallel()

	c := newStepClient(
		t,
		[]step{{method: "GET", uri: "/projects?name=eq.sales", profile: "config", response: "[" + projectRowJSON + "]"}},
	)

	resp, got := readDataSource(t, provider.NewProjectDataSource(), c, provider.ProjectDataModel{
		ID:        types.StringNull(),
		Name:      types.StringValue("sales"),
		UpdatedAt: types.StringNull(),
		UpdatedBy: types.StringNull(),
	})

	if len(got) != 0 {
		t.Fatalf("diagnostics = %+v, want none", got)
	}

	var state provider.ProjectDataModel

	resp.State.Get(context.Background(), &state)

	if state.ID.ValueString() != "sales" || state.UpdatedBy.ValueString() != "terraform" {
		t.Errorf("state = %+v, want the row of sales", state)
	}
}

func TestSchemaDataSource(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name   string
		config provider.SchemaDataModel
		uri    string
	}{
		{
			name: "by the physical name",
			config: provider.SchemaDataModel{
				Name:      types.StringValue("sales_orders"),
				Project:   types.StringNull(),
				ShortName: types.StringNull(),
			},
			uri: "/schemas?name=eq.sales_orders",
		},
		{
			name: "by a project and a short name",
			config: provider.SchemaDataModel{
				Name:      types.StringNull(),
				Project:   types.StringValue("sales"),
				ShortName: types.StringValue("orders"),
			},
			uri: "/schemas?project=eq.sales&short_name=eq.orders",
		},
		{
			name: "by a short name in the default project",
			config: provider.SchemaDataModel{
				Name:      types.StringNull(),
				Project:   types.StringNull(),
				ShortName: types.StringValue("orders"),
			},
			uri: "/schemas?project=eq.default&short_name=eq.orders",
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			apiClient := newStepClient(t, []step{{method: "GET", uri: testCase.uri, response: "[" + schemaRowJSON + "]"}})
			config := testCase.config
			null := types.StringNull()
			config.ID, config.Connection, config.Claim = null, null, null
			config.Encrypted, config.UpdatedAt, config.UpdatedBy = types.BoolNull(), types.StringNull(), types.StringNull()

			resp, got := readDataSource(t, provider.NewSchemaDataSource(), apiClient, config)

			if len(got) != 0 {
				t.Fatalf("diagnostics = %+v, want none", got)
			}

			var state provider.SchemaDataModel

			resp.State.Get(context.Background(), &state)

			if state.Name.ValueString() != "sales_orders" || state.Claim.ValueString() != "preferred_username" ||
				state.Connection.ValueString() != "test" {
				t.Errorf("state = %+v, want the schema row", state)
			}
		})
	}
}

func TestSchemaDataSourceReportsAMissingSchema(t *testing.T) {
	t.Parallel()

	c := newStepClient(t, []step{{response: "[]"}})

	_, got := readDataSource(t, provider.NewSchemaDataSource(), c, provider.SchemaDataModel{
		ID: types.StringNull(), Name: types.StringValue("none"), Project: types.StringNull(), ShortName: types.StringNull(),
		Connection: types.StringNull(), Claim: types.StringNull(), Encrypted: types.BoolNull(),
		UpdatedAt: types.StringNull(), UpdatedBy: types.StringNull(),
	})

	if len(got) != 1 || got[0].summary != "Couldn't read schema" {
		t.Fatalf("diagnostics = %+v, want the error of a missing schema", got)
	}
}

func TestTableDataSource(t *testing.T) {
	t.Parallel()

	c := newStepClient(t, []step{
		{method: "GET", uri: "/tables?name=eq.sales.orders", response: "[" + tableRowJSON + "]"},
		{method: "POST", uri: "/rpc/rules", response: rlsRowsJSON},
	})

	resp, got := readDataSource(t, provider.NewTableDataSource(), c, provider.TableModel{
		ID:           types.StringNull(),
		Name:         types.StringValue("sales.orders"),
		Schema:       types.StringNull(),
		Strategy:     types.StringNull(),
		N:            types.Int64Null(),
		CacheTTL:     types.Int64Null(),
		Partitioning: types.StringNull(),
		Sort:         types.ListNull(types.StringType),
		UpdatedAt:    types.StringNull(),
		UpdatedBy:    types.StringNull(),
	})

	if len(got) != 0 {
		t.Fatalf("diagnostics = %+v, want none", got)
	}

	var state provider.TableModel

	resp.State.Get(context.Background(), &state)

	if state.Schema.ValueString() != "sales_orders" || state.N.ValueInt64() != 3 || len(state.RLS) != 2 ||
		state.RLS[0].ColumnName.ValueString() != "unit_id" {
		t.Errorf("state = %+v, want the table with its two row policies", state)
	}
}

func TestDocumentDataSources(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name     string
		source   func() datasource.DataSource
		uri      string
		response string
	}{
		{
			name:     "config",
			source:   provider.NewConfigDataSource,
			uri:      "/rpc/current",
			response: `{"projects":{"sales":{"schemas":{"orders":{"connection":"test","tables":[]}}}}}`,
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			c := newStepClient(t, []step{{method: "GET", uri: testCase.uri, profile: "config", response: testCase.response}})

			resp, got := readDataSource(
				t,
				testCase.source(),
				c,
				provider.DocumentModel{ID: types.StringNull(), Document: types.StringNull()},
			)

			if len(got) != 0 {
				t.Fatalf("diagnostics = %+v, want none", got)
			}

			var state provider.DocumentModel

			resp.State.Get(context.Background(), &state)

			if state.ID.ValueString() != testCase.name || state.Document.ValueString() != testCase.response {
				t.Errorf("state = %+v, want the document %s", state, testCase.response)
			}
		})
	}
}

func TestSchemaHealthDataSource(t *testing.T) {
	t.Parallel()

	apiClient := newStepClient(
		t,
		[]step{
			{uri: "/health?name=eq.sales_orders", response: `[{"name":"sales_orders","schema_exists":true,"view_count":4}]`},
		},
	)

	resp, got := readDataSource(t, provider.NewSchemaHealthDataSource(), apiClient, provider.HealthModel{
		ID:           types.StringNull(),
		Name:         types.StringValue("sales_orders"),
		SchemaExists: types.BoolNull(),
		ViewCount:    types.Int64Null(),
	})

	if len(got) != 0 {
		t.Fatalf("diagnostics = %+v, want none", got)
	}

	var state provider.HealthModel

	resp.State.Get(context.Background(), &state)

	if !state.SchemaExists.ValueBool() || state.ViewCount.ValueInt64() != 4 {
		t.Errorf("state = %+v, want the schema but no access policy and 4 views", state)
	}
}

func TestTableSyncStateDataSource(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name          string
		response      string
		wantSignature types.String
	}{
		{
			name:          "a synced table",
			response:      `[{"schema":"s","name":"sales.orders","synced":true,"signature":"abc","partition_count":2}]`,
			wantSignature: types.StringValue("abc"),
		},
		{
			name:          "a table that was never synced",
			response:      `[{"schema":"s","name":"sales.orders","synced":false,"signature":null,"partition_count":0}]`,
			wantSignature: types.StringNull(),
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			c := newStepClient(t, []step{{uri: "/synced?name=eq.sales.orders", response: testCase.response}})

			resp, got := readDataSource(t, provider.NewTableSyncStateDataSource(), c, provider.SyncStateModel{
				ID:             types.StringNull(),
				Name:           types.StringValue("sales.orders"),
				Schema:         types.StringNull(),
				Synced:         types.BoolNull(),
				Signature:      types.StringNull(),
				PartitionCount: types.Int64Null(),
			})

			if len(got) != 0 {
				t.Fatalf("diagnostics = %+v, want none", got)
			}

			var state provider.SyncStateModel

			resp.State.Get(context.Background(), &state)

			if !state.Signature.Equal(testCase.wantSignature) {
				t.Errorf("signature = %v, want %v", state.Signature, testCase.wantSignature)
			}
		})
	}
}

func TestAuditDataSource(t *testing.T) {
	t.Parallel()

	entry := `[{"changed_at":"t","changed_by":null,"action":"insert","object":"tables","schema_name":"s","key":"k",` +
		`"old_row":null,"new_row":{"a":1}}]`

	tests := []struct {
		name   string
		schema types.String
		limit  types.Int64
		uri    string
	}{
		{
			name:   "the default limit",
			schema: types.StringNull(),
			limit:  types.Int64Null(),
			uri:    "/audit?order=changed_at.desc&limit=100",
		},
		{
			name:   "a schema and a limit",
			schema: types.StringValue("s"),
			limit:  types.Int64Value(5),
			uri:    "/audit?order=changed_at.desc&limit=5&schema_name=eq.s",
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			c := newStepClient(t, []step{{uri: testCase.uri, response: entry}})

			resp, got := readDataSource(
				t,
				provider.NewAuditDataSource(),
				c,
				provider.HistoryModel{ID: types.StringNull(), Schema: testCase.schema, Limit: testCase.limit},
			)

			if len(got) != 0 {
				t.Fatalf("diagnostics = %+v, want none", got)
			}

			var state provider.HistoryModel

			resp.State.Get(context.Background(), &state)

			if len(state.Entries) != 1 || state.Entries[0].NewRow.ValueString() != `{"a":1}` ||
				!state.Entries[0].OldRow.IsNull() ||
				!state.Entries[0].ChangedBy.IsNull() {
				t.Errorf("entries = %+v, want one insert with a JSON new row", state.Entries)
			}
		})
	}
}

func TestDataSourceWithoutAClientFails(t *testing.T) {
	t.Parallel()

	source := provider.NewProjectDataSource()
	s := dataSourceSchema(t, source)
	raw := tftypes.NewValue(s.Type().TerraformType(context.Background()), nil)
	resp := datasource.ReadResponse{State: tfsdk.State{Schema: s, Raw: raw}}

	source.Read(context.Background(), datasource.ReadRequest{Config: tfsdk.Config{Schema: s, Raw: raw}}, &resp)

	if got := summaries(collectDiagnostics(resp.Diagnostics)); len(got) != 1 || got[0] != "Unconfigured provider" {
		t.Errorf("diagnostics = %v, want the error of a missing client", got)
	}
}

//nolint:paralleltest // Acceptance tests share one OpenTofu run.
func TestAccDataSources(t *testing.T) {
	t.Setenv(provider.EnvClientID, "terraform_project")
	project := testAccBoundProject
	table := "p.d." + testAccName()

	testAccCleanup(t, "projects", client.Eq("name", project))
	testAccCleanup(t, "schemas", client.Eq("project", project))
	testAccCleanup(t, "tables", client.Eq("name", table))

	config := tableAccConfig(project, table, 30, [2]string{"unit_id", "unit"}) + `
data "data_proxy_project" "this" {
  provider = data-proxy
  name     = data_proxy_project.this.name
}

data "data_proxy_schema" "by_parts" {
  provider   = data-proxy
  project    = data_proxy_project.this.name
  short_name = "orders"

  depends_on = [data_proxy_schema.this]
}

data "data_proxy_table" "this" {
  provider = data-proxy
  name     = data_proxy_table.this.name
}

data "data_proxy_config" "this" {
  provider   = data-proxy
  depends_on = [data_proxy_table.this]
}

data "data_proxy_audit" "this" {
  provider   = data-proxy
  schema     = data_proxy_schema.this.name
  limit      = 5
  depends_on = [data_proxy_table.this]
}

`

	acc.Test(t, acc.TestCase{
		PreCheck:                 func() { testAccPreCheck(t) },
		ProtoV6ProviderFactories: testAccProviderFactories(),
		Steps: []acc.TestStep{
			{
				Config: config,
				Check: acc.ComposeAggregateTestCheckFunc(
					acc.TestCheckResourceAttr("data.data_proxy_project.this", "id", project),
					acc.TestCheckResourceAttr("data.data_proxy_schema.by_parts", "name", project+"__orders"),
					acc.TestCheckResourceAttr("data.data_proxy_schema.by_parts", "claim", "preferred_username"),
					acc.TestCheckResourceAttr("data.data_proxy_schema.by_parts", "connection_name", "test"),
					acc.TestCheckResourceAttr("data.data_proxy_table.this", "cache_ttl", "30"),
					acc.TestCheckResourceAttr("data.data_proxy_table.this", "rls.0.attribute", "unit"),
					acc.TestCheckResourceAttrWith("data.data_proxy_audit.this", "entries.#", func(value string) error {
						if value == "0" {
							return fmt.Errorf("%w: the history of %s", errNoEntry, project)
						}

						return nil
					}),
					acc.TestCheckResourceAttrWith("data.data_proxy_config.this", "document", func(value string) error {
						var document struct {
							Projects map[string]struct {
								Schemas map[string]map[string]json.RawMessage `json:"schemas"`
							} `json:"projects"`
						}

						err := json.Unmarshal([]byte(value), &document)
						if err != nil {
							return fmt.Errorf("decode the export: %w", err)
						}

						schema := document.Projects[project].Schemas["orders"]
						if string(schema["connection"]) != `"test"` {
							return fmt.Errorf("%w: the export needs connection test in %s.orders", errNoEntry, project)
						}
						for _, obsolete := range []string{"source", "settings"} {
							if _, exists := schema[obsolete]; exists {
								return fmt.Errorf("%w: the export contains obsolete %s", errNoEntry, obsolete)
							}
						}

						return nil
					}),
				),
			},
		},
	})
}

//nolint:paralleltest // Acceptance tests share one OpenTofu run.
func TestAccSchemaHealthInTheBoundProject(t *testing.T) {
	acc.Test(t, acc.TestCase{
		PreCheck:                 func() { testAccPreCheck(t) },
		ProtoV6ProviderFactories: testAccProviderFactories(),
		Steps: []acc.TestStep{{
			Config: fmt.Sprintf(`
data "data_proxy_schema_health" "this" {
  provider = data-proxy
  name = %q
}
`, testAccProvisionedSchema),
			Check: acc.TestCheckResourceAttr("data.data_proxy_schema_health.this", "schema_exists", "true"),
		}},
	})
}
