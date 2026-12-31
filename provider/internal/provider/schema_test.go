package provider_test

import (
	"context"
	"data-proxy/internal/client"
	"data-proxy/internal/provider"
	"fmt"
	"net/http"
	"strings"
	"testing"

	"github.com/hashicorp/terraform-plugin-framework/resource"
	"github.com/hashicorp/terraform-plugin-framework/types"
	acc "github.com/hashicorp/terraform-plugin-testing/helper/resource"
)

// schemaRowJSON is the row that the fake API answers for the schema orders of the project sales.
const schemaRowJSON = `{"name":"sales_orders","project":"sales","short_name":"orders","connection":"test",` +
	`"claim":"preferred_username","encrypted":false,"updated_at":"2026-01-01T00:00:00Z","updated_by":"terraform"}`

// healthReadyStep() is the answer of the health view for a schema that exists.
func healthReadyStep() step {
	return step{
		method:   http.MethodGet,
		uri:      "/health?name=eq.sales_orders",
		response: `[{"name":"sales_orders","schema_exists":true,"view_count":0}]`,
	}
}

// probeReadyStep() is the answer of PostgREST for a schema that it serves.
func probeReadyStep() step {
	return step{method: http.MethodGet, uri: "/", profile: "sales_orders", response: "{}"}
}

// probeGoneStep() is the answer of PostgREST for a schema that it no longer serves.
func probeGoneStep() step {
	return step{
		method:   http.MethodGet,
		uri:      "/",
		profile:  "sales_orders",
		status:   http.StatusNotAcceptable,
		response: `{"code":"PGRST106","message":"The schema must be one of the following"}`,
	}
}

// newTestSchema makes the schema resource with no retry delay, and with a client that follows the steps.
func newTestSchema(t *testing.T, steps []step) resource.Resource {
	t.Helper()

	testSchema := provider.SchemaResourceWithNoRetry()

	return configured(t, testSchema, newStepClient(t, steps))
}

// schemaPlan returns the planned model of a new schema. The create timeout is the text that the test passes.
func schemaPlan(createTimeout string) provider.SchemaModel {
	return provider.SchemaModel{
		ID:                 types.StringUnknown(),
		Project:            types.StringValue("sales"),
		ShortName:          types.StringValue("orders"),
		Name:               types.StringUnknown(),
		Connection:         types.StringValue("test"),
		Claim:              types.StringValue("preferred_username"),
		Encrypted:          types.BoolValue(false),
		DeletionProtection: types.BoolValue(true),
		UpdatedAt:          types.StringUnknown(),
		UpdatedBy:          types.StringUnknown(),
		Timeouts:           makeTimeouts(createTimeout, ""),
	}
}

// schemaState returns the model of a schema that exists. The arguments set the deletion protection and the delete
// timeout.
func schemaState(protected bool, deleteTimeout string) provider.SchemaModel {
	model := schemaPlan("")
	provider.ApplySchemaRow(&model, client.Schema{
		Name: "sales_orders", Project: "sales", ShortName: "orders", Connection: "test",
		Claim: new("preferred_username"), UpdatedAt: "old", UpdatedBy: "old",
	})
	model.DeletionProtection = types.BoolValue(protected)
	model.Timeouts = makeTimeouts("", deleteTimeout)

	return model
}

func TestSchemaConnectionContract(t *testing.T) {
	t.Parallel()

	s := resourceSchema(t, provider.SchemaResourceWithNoRetry())
	connection, exists := s.Attributes["connection_name"]
	if !exists {
		t.Fatal("the schema must declare a connection_name attribute")
	}

	if !connection.IsRequired() || connection.IsOptional() || connection.IsComputed() {
		t.Errorf("connection = %+v, want a required attribute without a default", connection)
	}

	data := dataSourceSchema(t, provider.NewSchemaDataSource())
	if connection, exists := data.Attributes["connection_name"]; !exists || !connection.IsComputed() {
		t.Error("the schema data source must expose the connection")
	}

	for _, obsolete := range []string{"source", "settings", "connection"} {
		if _, exists := s.Attributes[obsolete]; exists {
			t.Errorf("the schema must reject obsolete %s input", obsolete)
		}
		if _, exists := data.Attributes[obsolete]; exists {
			t.Errorf("the schema data source must not expose %s", obsolete)
		}
	}
}

func TestSchemaCreate(t *testing.T) {
	t.Parallel()

	create := step{
		method:   "POST",
		uri:      "/schemas",
		profile:  "config",
		status:   201,
		response: "[" + schemaRowJSON + "]",
		body: `{"project":"sales","short_name":"orders","connection":"test",` +
			`"claim":"preferred_username","encrypted":false}`,
	}

	tests := []struct {
		name          string
		createTimeout string
		steps         []step
		wantSummary   string
	}{
		{
			name:  "adds the schema and waits until it is provisioned",
			steps: []step{create, healthReadyStep(), probeReadyStep()},
		},
		{name: "skips the wait with a timeout of zero", createTimeout: "0s", steps: []step{create}},
		{
			name:          "keeps the schema when the wait fails",
			createTimeout: "1ns",
			steps:         []step{create},
			wantSummary:   "The schema is not ready",
		},
		{
			name:        "reports a refused write",
			steps:       []step{{status: 403, response: `{"code":"42501","message":"denied"}`}},
			wantSummary: "Couldn't create the schema",
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			testSchema := newTestSchema(t, testCase.steps)
			s := resourceSchema(t, testSchema)
			resp := resource.CreateResponse{State: nullState(s)}

			testSchema.Create(
				context.Background(),
				resource.CreateRequest{Plan: makePlan(t, s, schemaPlan(testCase.createTimeout))},
				&resp,
			)

			got := summaries(collectDiagnostics(resp.Diagnostics))

			if testCase.wantSummary != "" {
				if len(got) != 1 || got[0] != testCase.wantSummary {
					t.Fatalf("diagnostics = %v, want %q", got, testCase.wantSummary)
				}
			} else if len(got) != 0 {
				t.Fatalf("diagnostics = %v, want none", got)
			}

			if testCase.wantSummary == "Couldn't create the schema" {
				if !resp.State.Raw.IsNull() {
					t.Errorf("state = %v, want none after a refused write", resp.State.Raw)
				}

				return
			}

			var state provider.SchemaModel

			resp.State.Get(context.Background(), &state)

			if state.Name.ValueString() != "sales_orders" || state.ID.ValueString() != "sales_orders" {
				t.Errorf("name = %q, id = %q, want the physical name", state.Name.ValueString(), state.ID.ValueString())
			}

			if state.Connection.ValueString() != "test" {
				t.Errorf("connection = %q, want test", state.Connection.ValueString())
			}
		})
	}
}

func TestSchemaRead(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		steps       []step
		wantRemoved bool
		wantSummary string
	}{
		{
			name:  "refreshes the row",
			steps: []step{{method: "GET", uri: "/schemas?name=eq.sales_orders", response: "[" + schemaRowJSON + "]"}},
		},
		{name: "drops a schema that no longer exists", steps: []step{{response: "[]"}}, wantRemoved: true},
		{
			name:        "reports a read that fails",
			steps:       []step{{status: 403, response: `{"code":"42501","message":"denied"}`}},
			wantSummary: "Couldn't read the schema",
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			testSchema := newTestSchema(t, testCase.steps)
			s := resourceSchema(t, testSchema)
			model := schemaState(true, "")
			model.Connection = types.StringValue("stale")
			state := makeState(t, s, model)
			resp := resource.ReadResponse{State: state}

			testSchema.Read(context.Background(), resource.ReadRequest{State: state}, &resp)

			got := summaries(collectDiagnostics(resp.Diagnostics))

			switch {
			case testCase.wantSummary != "":
				if len(got) != 1 || got[0] != testCase.wantSummary {
					t.Fatalf("diagnostics = %v, want %q", got, testCase.wantSummary)
				}
			case testCase.wantRemoved:
				if !resp.State.Raw.IsNull() {
					t.Errorf("state = %v, want it removed", resp.State.Raw)
				}
			default:
				var read provider.SchemaModel

				resp.State.Get(context.Background(), &read)

				if read.UpdatedAt.ValueString() != "2026-01-01T00:00:00Z" || read.Connection.ValueString() != "test" {
					t.Errorf("state = %+v, want the refreshed row with its connection", read)
				}
			}
		})
	}
}

// TestSchemaUpdate checks an update that the server accepts, and one that it refuses.
func TestSchemaUpdate(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		step        step
		wantSummary string
		wantDetail  string
	}{
		{
			name: "the server accepts the write",
			step: step{
				method: "PATCH", uri: "/schemas?name=eq.sales_orders", profile: "config",
				response: "[" + strings.ReplaceAll(schemaRowJSON, `"connection":"test"`, `"connection":"warehouse"`) + "]",
				body:     `{"connection":"warehouse","claim":"preferred_username","encrypted":false}`,
			},
		},
		{
			name: "the server refuses the write",
			step: step{
				status:   400,
				response: `{"code":"23514","message":"The name of schema sales_orders can't change"}`,
			},
			wantSummary: "Couldn't update the schema",
			wantDetail:  "can't change",
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			res := newTestSchema(t, []step{testCase.step})
			s := resourceSchema(t, res)
			plan := schemaState(true, "")
			plan.Connection = types.StringValue("warehouse")
			resp := resource.UpdateResponse{State: makeState(t, s, plan)}

			res.Update(context.Background(), resource.UpdateRequest{Plan: makePlan(t, s, plan), State: makeState(t, s, plan)}, &resp)

			got := collectDiagnostics(resp.Diagnostics)

			if testCase.wantSummary == "" {
				if len(got) != 0 {
					t.Fatalf("diagnostics = %+v, want none", got)
				}

				var state provider.SchemaModel
				resp.State.Get(context.Background(), &state)
				if state.Connection.ValueString() != "warehouse" {
					t.Errorf("connection = %q, want warehouse", state.Connection.ValueString())
				}

				return
			}

			if len(got) != 1 || got[0].summary != testCase.wantSummary || !strings.Contains(got[0].detail, testCase.wantDetail) {
				t.Fatalf("diagnostics = %+v, want %q with %q", got, testCase.wantSummary, testCase.wantDetail)
			}
		})
	}
}

func TestSchemaDelete(t *testing.T) {
	t.Parallel()

	deleteStep := step{method: "DELETE", uri: "/schemas?name=eq.sales_orders", profile: "config", response: "[]"}

	tests := []struct {
		name          string
		protected     bool
		deleteTimeout string
		steps         []step
		wantSummary   string
	}{
		{
			name:        "refuses while the schema has deletion protection",
			protected:   true,
			wantSummary: "The schema has deletion protection",
		},
		{name: "removes the schema and waits until the sync drops it", steps: []step{deleteStep, probeGoneStep()}},
		{name: "skips the wait with a timeout of zero", deleteTimeout: "0s", steps: []step{deleteStep}},
		{
			name:        "reports a refused delete",
			steps:       []step{{status: 403, response: `{"code":"42501","message":"denied"}`}},
			wantSummary: "Couldn't delete the schema",
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			testSchema := newTestSchema(t, testCase.steps)
			s := resourceSchema(t, testSchema)
			state := makeState(t, s, schemaState(testCase.protected, testCase.deleteTimeout))
			resp := resource.DeleteResponse{State: state}

			testSchema.Delete(context.Background(), resource.DeleteRequest{State: state}, &resp)

			got := summaries(collectDiagnostics(resp.Diagnostics))

			switch {
			case testCase.wantSummary == "" && len(got) != 0:
				t.Fatalf("diagnostics = %v, want none", got)
			case testCase.wantSummary != "" && (len(got) != 1 || got[0] != testCase.wantSummary):
				t.Fatalf("diagnostics = %v, want %q", got, testCase.wantSummary)
			}
		})
	}
}

// TestSchemaImportKeepsDeletionProtection checks that an imported schema has its name and deletion protection.
func TestSchemaImportKeepsDeletionProtection(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name string
		id   string
	}{
		{name: "a physical name", id: "sales_orders"},
		{name: "a name with a project prefix", id: "proj_orders"},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			res := newTestSchema(t, nil)
			s := resourceSchema(t, res)
			resp := resource.ImportStateResponse{State: nullState(s)}

			as[resource.ResourceWithImportState](t, res).ImportState(
				context.Background(),
				resource.ImportStateRequest{ID: testCase.id},
				&resp,
			)

			var state provider.SchemaModel

			resp.State.Get(context.Background(), &state)

			if state.Name.ValueString() != testCase.id || !state.DeletionProtection.ValueBool() {
				t.Errorf("state = %+v, want the name %q and deletion protection", state, testCase.id)
			}
		})
	}
}

//nolint:paralleltest // Acceptance tests share one OpenTofu run.
func TestAccSchemaResource(t *testing.T) {
	t.Setenv(provider.EnvClientID, "terraform_project")
	project := testAccBoundProject
	testAccCleanup(t, "projects", client.Eq("name", project))
	testAccCleanup(t, "schemas", client.Eq("project", project))

	physical := project + "__orders"

	acc.Test(t, acc.TestCase{
		PreCheck:                 func() { testAccPreCheck(t) },
		ProtoV6ProviderFactories: testAccProviderFactories(),
		Steps: []acc.TestStep{
			{
				Config: schemaConfig(project, "orders", "preferred_username"),
				Check: acc.ComposeAggregateTestCheckFunc(
					acc.TestCheckResourceAttr("data_proxy_schema.this", "name", physical),
					acc.TestCheckResourceAttr("data_proxy_schema.this", "id", physical),
					acc.TestCheckResourceAttr("data_proxy_schema.this", "connection_name", "test"),
					acc.TestCheckResourceAttr("data_proxy_schema.this", "claim", "preferred_username"),
				),
			},
			{
				Config: schemaConfig(project, "orders", "email"),
				Check:  acc.TestCheckResourceAttr("data_proxy_schema.this", "claim", "email"),
			},
			{
				ResourceName:            "data_proxy_schema.this",
				ImportState:             true,
				ImportStateVerify:       true,
				ImportStateVerifyIgnore: []string{"deletion_protection", "timeouts"},
			},
			{
				Config: schemaConfig(project, "invoices", "email"),
				Check:  acc.TestCheckResourceAttr("data_proxy_schema.this", "name", project+"__invoices"),
			},
		},
	})
}

//nolint:paralleltest // Acceptance tests share one OpenTofu run.
func TestAccSchemaResourceInTheDefaultProject(t *testing.T) {
	short := testAccName()
	testAccCleanup(t, "schemas", client.Eq("name", "default__"+short))

	acc.Test(t, acc.TestCase{
		PreCheck:                 func() { testAccPreCheck(t) },
		ProtoV6ProviderFactories: testAccProviderFactories(),
		Steps: []acc.TestStep{
			{
				Config: fmt.Sprintf(`
resource "data_proxy_schema" "this" {
  provider            = data-proxy
  short_name          = %q
  connection_name     = "test"
  deletion_protection = false

  timeouts {
    create = "0s"
    delete = "0s"
  }
}
`, short),
				Check: acc.ComposeAggregateTestCheckFunc(
					acc.TestCheckResourceAttr("data_proxy_schema.this", "project", "default"),
					acc.TestCheckResourceAttr("data_proxy_schema.this", "name", "default__"+short),
				),
			},
		},
	})
}
