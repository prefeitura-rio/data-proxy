package provider_test

import (
	"context"
	"data-proxy/internal/client"
	"data-proxy/internal/provider"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"github.com/hashicorp/terraform-plugin-framework/resource"
	"github.com/hashicorp/terraform-plugin-framework/types"
	acc "github.com/hashicorp/terraform-plugin-testing/helper/resource"
	"github.com/hashicorp/terraform-plugin-testing/terraform"
)

// newTestGrant makes the grant resource with no retry delay, and with a client that follows the steps.
func newTestGrant(t *testing.T, steps []step) resource.Resource {
	t.Helper()

	testGrant := provider.GrantResourceWithNoRetry()

	return configured(t, testGrant, newStepClient(t, steps))
}

// grantConfig returns the model of a grant. The ID is the one that the test passes.
func grantConfig(id types.String) provider.GrantModel {
	return provider.GrantModel{
		ID:        id,
		Scope:     types.StringValue("sales.orders"),
		Subject:   types.StringValue("reader@example.org"),
		Attribute: types.StringValue("unit"),
		Value:     types.StringValue("42"),
	}
}

// The request and the row of the tests: a grant of the unit 42 on the schema sales.orders.
const (
	grantURI  = "/policies?scope=eq.sales.orders&subject=eq.reader%40example.org&attribute=eq.unit&value=eq.42"
	grantJSON = `{"scope":"sales.orders","subject":"reader@example.org","attribute":"unit","value":"42"}`
)

func TestGrantCreate(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		steps       []step
		wantSummary string
		wantDetail  string
	}{
		{
			name:  "adds a row",
			steps: []step{{method: "POST", uri: "/policies", profile: "access", status: 201, body: grantJSON}},
		},
		{
			name:        "names the permission of a refused write",
			steps:       []step{{status: 403, response: `{"code":"42501","message":"denied"}`}},
			wantSummary: "Couldn't create the grant",
			wantDetail:  "create_policy",
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			testGrant := newTestGrant(t, testCase.steps)
			s := resourceSchema(t, testGrant)
			plan := makePlan(t, s, grantConfig(types.StringUnknown()))
			resp := resource.CreateResponse{State: nullState(s)}

			testGrant.Create(context.Background(), resource.CreateRequest{Plan: plan}, &resp)

			got := collectDiagnostics(resp.Diagnostics)

			if testCase.wantSummary != "" {
				if len(got) != 1 || got[0].summary != testCase.wantSummary ||
					!strings.Contains(got[0].detail, testCase.wantDetail) {
					t.Fatalf("diagnostics = %+v, want %q with %q", got, testCase.wantSummary, testCase.wantDetail)
				}

				return
			}

			if len(got) != 0 {
				t.Fatalf("diagnostics = %+v, want none", got)
			}

			var state provider.GrantModel

			resp.State.Get(context.Background(), &state)

			if want := "sales.orders/reader@example.org/unit/42"; state.ID.ValueString() != want {
				t.Errorf("id = %q, want %q", state.ID.ValueString(), want)
			}
		})
	}
}

func TestGrantRead(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		steps       []step
		wantRemoved bool
		wantSummary string
	}{
		{
			name:  "finds the row",
			steps: []step{{method: "GET", uri: grantURI, profile: "access", response: "[" + grantJSON + "]"}},
		},
		{name: "drops a row that no longer exists", steps: []step{{response: "[]"}}, wantRemoved: true},
		{
			name:        "reports a read that fails",
			steps:       []step{{status: 403, response: `{"code":"42501","message":"denied"}`}},
			wantSummary: "Couldn't read the grant",
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			testGrant := newTestGrant(t, testCase.steps)
			s := resourceSchema(t, testGrant)
			state := makeState(t, s, grantConfig(types.StringValue("sales.orders/reader@example.org/unit/42")))
			resp := resource.ReadResponse{State: state}

			testGrant.Read(context.Background(), resource.ReadRequest{State: state}, &resp)

			got := collectDiagnostics(resp.Diagnostics)

			switch {
			case testCase.wantSummary != "":
				if len(got) != 1 || got[0].summary != testCase.wantSummary {
					t.Fatalf("diagnostics = %+v, want %q", got, testCase.wantSummary)
				}
			case testCase.wantRemoved:
				if !resp.State.Raw.IsNull() {
					t.Errorf("state = %v, want it removed", resp.State.Raw)
				}
			case len(got) != 0:
				t.Fatalf("diagnostics = %+v, want none", got)
			}
		})
	}
}

func TestGrantDelete(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		steps       []step
		wantSummary string
	}{
		{name: "removes the row", steps: []step{{method: "DELETE", uri: grantURI, profile: "access", response: "[]"}}},
		{
			name:        "reports a refused delete",
			steps:       []step{{status: 403, response: `{"code":"42501","message":"denied"}`}},
			wantSummary: "Couldn't delete the grant",
		},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			testGrant := newTestGrant(t, testCase.steps)
			s := resourceSchema(t, testGrant)
			state := makeState(t, s, grantConfig(types.StringValue("x")))
			resp := resource.DeleteResponse{State: state}

			testGrant.Delete(context.Background(), resource.DeleteRequest{State: state}, &resp)

			got := summaries(collectDiagnostics(resp.Diagnostics))

			switch {
			case testCase.wantSummary != "" && (len(got) != 1 || got[0] != testCase.wantSummary):
				t.Fatalf("diagnostics = %v, want %q", got, testCase.wantSummary)
			case testCase.wantSummary == "" && len(got) != 0:
				t.Fatalf("diagnostics = %v, want none", got)
			}
		})
	}
}

func TestGrantScopePattern(t *testing.T) {
	t.Parallel()

	tests := []struct {
		scope string
		ok    bool
	}{
		{"*", true},
		{"sales", true},
		{"sales.orders", true},
		{"sales.orders.items", true},
		{"sales.orders.Items-1", true},
		{"", false},
		{"Sales", false},
		{"sales.", false},
		{"sales.orders.items.more", false},
		{"sales.o rders", false},
		{"*.orders", false},
	}

	for _, testCase := range tests {
		t.Run(testCase.scope, func(t *testing.T) {
			t.Parallel()

			if got := provider.GrantScope().MatchString(testCase.scope); got != testCase.ok {
				t.Errorf("grantScope.MatchString(%q) = %t, want %t", testCase.scope, got, testCase.ok)
			}
		})
	}
}

func TestParseGrantID(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name    string
		id      string
		want    client.Grant
		wantErr bool
	}{
		{
			name: "a unit",
			id:   "s.t/me@example.org/unit/42",
			want: client.Grant{Scope: "s.t", Subject: "me@example.org", Attribute: "unit", Value: "42"},
		},
		{name: "every project", id: "*/svc/*/*", want: client.Grant{Scope: "*", Subject: "svc", Attribute: "*", Value: "*"}},
		{
			name: "a subject with slashes",
			id:   "s/a/b/c/unit/7",
			want: client.Grant{Scope: "s", Subject: "a/b/c", Attribute: "unit", Value: "7"},
		},
		{name: "too few parts", id: "s/me", wantErr: true},
		{name: "no scope", id: "/me/unit/1", wantErr: true},
		{name: "a scope that is not one", id: "Bad/me/unit/1", wantErr: true},
		{name: "no unit", id: "s/svc//", wantErr: true},
	}

	for _, testCase := range tests {
		t.Run(testCase.name, func(t *testing.T) {
			t.Parallel()

			grant, err := provider.ParseGrantID(testCase.id)

			if testCase.wantErr {
				if err == nil {
					t.Fatalf("parseGrantID(%q) = %+v, want an error", testCase.id, grant)
				}

				return
			}

			if err != nil || grant != testCase.want {
				t.Errorf("parseGrantID(%q) = %+v, %v, want %+v", testCase.id, grant, err, testCase.want)
			}
		})
	}
}

func TestGrantImport(t *testing.T) {
	t.Parallel()

	testGrant := newTestGrant(t, nil)
	grantSchema := resourceSchema(t, testGrant)
	importer := as[resource.ResourceWithImportState](t, testGrant)

	t.Run("sets the parts of the ID", func(t *testing.T) {
		t.Parallel()

		resp := resource.ImportStateResponse{State: nullState(grantSchema)}

		importer.ImportState(context.Background(), resource.ImportStateRequest{ID: "s.t/me@example.org/unit/42"}, &resp)

		var state provider.GrantModel

		resp.State.Get(context.Background(), &state)

		if state.Scope.ValueString() != "s.t" || state.Subject.ValueString() != "me@example.org" ||
			state.Value.ValueString() != "42" {
			t.Errorf("state = %+v, want the parts of the ID", state)
		}
	})

	t.Run("refuses an ID without the parts", func(t *testing.T) {
		t.Parallel()

		resp := resource.ImportStateResponse{State: nullState(grantSchema)}

		importer.ImportState(context.Background(), resource.ImportStateRequest{ID: "nope"}, &resp)

		if got := summaries(collectDiagnostics(resp.Diagnostics)); len(got) != 1 || got[0] != "Invalid import ID" {
			t.Errorf("diagnostics = %v, want the error of the ID", got)
		}
	})
}

func TestGrantUpdateNeverRuns(t *testing.T) {
	t.Parallel()

	testGrant := newTestGrant(t, nil)
	resp := resource.UpdateResponse{}

	testGrant.Update(context.Background(), resource.UpdateRequest{}, &resp)

	if got := summaries(collectDiagnostics(resp.Diagnostics)); len(got) != 1 || got[0] != "A grant can't change" {
		t.Errorf("diagnostics = %v, want the error of an update", got)
	}
}

// TestAccGrantResource checks, with a real Terraform, that a grant is created, imported and destroyed.
//
//nolint:paralleltest // Acceptance tests share one OpenTofu run.
func TestAccGrantResource(t *testing.T) {
	subject := testAccName() + "@example.org"
	scope := strings.Replace(testAccProvisionedSchema, "__", ".", 1)

	config := fmt.Sprintf(`
resource "data_proxy_grant" "this" {
  provider  = data-proxy
  scope     = %q
  subject   = %q
  attribute = "unit"
  value   = "1"
}
`, scope, subject)

	destroyed := func(*terraform.State) error {
		c, err := testAccClient()
		if err != nil {
			return err
		}

		rows, err := c.ListGrants(
			context.Background(),
			client.Grant{Scope: scope, Subject: subject, Attribute: "unit", Value: "1"},
		)
		if err != nil {
			return fmt.Errorf("list the grants of %s: %w", subject, err)
		}

		if len(rows) != 0 {
			return fmt.Errorf("%w: the grant of %s", errStillExists, subject)
		}

		return nil
	}

	acc.Test(t, acc.TestCase{
		PreCheck:                 func() { testAccPreCheck(t) },
		ProtoV6ProviderFactories: testAccProviderFactories(),
		CheckDestroy:             destroyed,
		Steps: []acc.TestStep{
			{
				Config: config,
				Check:  acc.TestCheckResourceAttr("data_proxy_grant.this", "id", fmt.Sprintf("%s/%s/unit/1", scope, subject)),
			},
			{
				ResourceName:                         "data_proxy_grant.this",
				ImportState:                          true,
				ImportStateVerify:                    true,
				ImportStateVerifyIdentifierAttribute: "id",
			},
		},
	})
}

func TestIntervalGrantCreate(t *testing.T) {
	t.Parallel()
	body := `{"scope":"sales.orders","subject":"reader@example.org","attribute":"account","interval":{"type":"number","lower":"1","upper":"1000","bounds":"[)"}}`
	res := newTestGrant(t, []step{{method: "POST", uri: "/policies", body: body, status: 201, response: "[]"}})
	schema := resourceSchema(t, res)
	model := grantConfig(types.StringNull())
	model.Attribute = types.StringValue("account")
	model.Value = types.StringNull()
	model.Interval = &provider.GrantIntervalModel{Type: types.StringValue("number"), Lower: types.StringValue("1"), Upper: types.StringValue("1000"), Bounds: types.StringValue("[)")}
	resp := resource.CreateResponse{State: nullState(schema)}
	res.Create(context.Background(), resource.CreateRequest{Plan: makePlan(t, schema, model)}, &resp)
	if resp.Diagnostics.HasError() {
		t.Fatal(resp.Diagnostics)
	}
	var saved provider.GrantModel
	if diags := resp.State.Get(context.Background(), &saved); diags.HasError() {
		t.Fatal(diags)
	}
	parsed, err := provider.ParseGrantID(saved.ID.ValueString())
	if err != nil || parsed.Interval == nil || *parsed.Interval.Lower != "1" || parsed.Interval.Bounds != "[)" {
		t.Fatalf("interval identity = %+v, %v", parsed, err)
	}
}

//nolint:paralleltest // Acceptance tests share one OpenTofu run.
func TestAccIntervalGrantResource(t *testing.T) {
	for _, tc := range []struct{ name, kind, lower, upper string }{
		{"large-integers", "number", "9007199254740993", "9007199254740994"},
		{"timezone-identity", "timestamptz", "2026-01-01T01:00:00+01:00", "2026-01-01T02:00:00Z"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			subject := testAccName() + "@example.org"
			scope := strings.Replace(testAccProvisionedSchema, "__", ".", 1)
			config := fmt.Sprintf(`
resource "data_proxy_grant" "this" {
  provider = data-proxy
  scope = %q
  subject = %q
  attribute = "account"
  interval = {
    type = %q
    lower = %q
    upper = %q
    bounds = "[)"
  }
}
`, scope, subject, tc.kind, tc.lower, tc.upper)
			acc.Test(t, acc.TestCase{
				PreCheck:                 func() { testAccPreCheck(t) },
				ProtoV6ProviderFactories: testAccProviderFactories(),
				Steps: []acc.TestStep{
					{Config: config, Check: acc.ComposeTestCheckFunc(
						acc.TestCheckResourceAttr("data_proxy_grant.this", "interval.lower", tc.lower),
						acc.TestCheckResourceAttr("data_proxy_grant.this", "interval.upper", tc.upper),
						acc.TestCheckResourceAttr("data_proxy_grant.this", "interval.bounds", "[)"),
					)},
					{ResourceName: "data_proxy_grant.this", ImportState: true, ImportStateVerify: true},
					{Config: config, PlanOnly: true},
				},
			})
		})
	}
}

func TestIntervalIDRejectsLegacyPrefix(t *testing.T) {
	t.Parallel()
	lower := "1"
	payload, err := json.Marshal(client.Grant{
		Scope: "default.test", Subject: "reader", Attribute: "region",
		Interval: &client.Interval{Type: "number", Lower: &lower, Bounds: "[]"},
	})
	if err != nil {
		t.Fatal(err)
	}
	id := "interval:" + base64.RawURLEncoding.EncodeToString(payload)
	if _, err := provider.ParseGrantID(id); err != nil {
		t.Fatal(err)
	}
	legacy := "range:" + strings.TrimPrefix(id, "interval:")
	if _, err := provider.ParseGrantID(legacy); err == nil {
		t.Fatal("accepted the removed range prefix")
	}
}
