package provider

import (
	"context"
	"data-proxy/internal/client"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"

	"github.com/hashicorp/terraform-plugin-framework-validators/stringvalidator"
	"github.com/hashicorp/terraform-plugin-framework/path"
	"github.com/hashicorp/terraform-plugin-framework/resource"
	"github.com/hashicorp/terraform-plugin-framework/resource/schema"
	"github.com/hashicorp/terraform-plugin-framework/resource/schema/planmodifier"
	"github.com/hashicorp/terraform-plugin-framework/resource/schema/stringdefault"
	"github.com/hashicorp/terraform-plugin-framework/resource/schema/stringplanmodifier"
	"github.com/hashicorp/terraform-plugin-framework/schema/validator"
	"github.com/hashicorp/terraform-plugin-framework/types"
)

var (
	_ resource.Resource                = (*grantResource)(nil)
	_ resource.ResourceWithConfigure   = (*grantResource)(nil)
	_ resource.ResourceWithImportState = (*grantResource)(nil)
)

// grantScope is the pattern of a scope: `*` for every project, or `project`, `project.schema` or
// `project.schema.table`. A table is a label of the ltree column.
var grantScope = regexp.MustCompile(`^(\*|[a-z][a-z0-9]{0,29}(\.[a-z][a-z0-9_]{0,55}(\.[A-Za-z0-9_-]{1,56})?)?)$`)

// grantResource is the resource data_proxy_grant. It adds and removes one row of access.policies.
type grantResource struct {
	client  *client.Client
	backoff client.Backoff
}

// grantModel is the Terraform state of a grant.
type grantModel struct {
	ID        types.String        `tfsdk:"id"`
	Scope     types.String        `tfsdk:"scope"`
	Subject   types.String        `tfsdk:"subject"`
	Attribute types.String        `tfsdk:"attribute"`
	Value     types.String        `tfsdk:"value"`
	Interval  *grantIntervalModel `tfsdk:"interval"`
}

// grantIntervalModel keeps endpoints as strings, including exact decimals and timezone offsets.
type grantIntervalModel struct {
	Type   types.String `tfsdk:"type"`
	Lower  types.String `tfsdk:"lower"`
	Upper  types.String `tfsdk:"upper"`
	Bounds types.String `tfsdk:"bounds"`
}

// newGrantResource makes the resource data_proxy_grant.
func newGrantResource() resource.Resource {
	return &grantResource{backoff: client.DefaultBackoff()}
}

// grantID joins the four columns of a grant into its ID.
func grantID(grant client.Grant) (string, error) {
	if grant.Interval == nil {
		return strings.Join([]string{grant.Scope, grant.Subject, grant.Attribute, grant.Value}, "/"), nil
	}
	normalized := grant.Interval.Normalized()
	grant.Interval = &normalized
	encoded, err := json.Marshal(grant)
	if err != nil {
		return "", fmt.Errorf("encode interval identity: %w", err)
	}
	return "interval:" + base64.RawURLEncoding.EncodeToString(encoded), nil
}

// The errors of an import ID that is not a grant, for [errors.Is].
var (
	// errGrantIDParts is an ID that has fewer than four parts.
	errGrantIDParts = errors.New("must be scope/subject/attribute/value")
	// errGrantIDValue is an ID that has a bad scope, or an empty subject, attribute or value.
	errGrantIDValue = errors.New("needs a scope, a subject and the attribute and value")
)

// grantIDParts is the number of parts of a grant ID: the scope, the subject, the attribute and the value.
const grantIDParts = 4

// parseGrantID splits an import ID into a grant. The subject can hold slashes, because the ID ends with the attribute and value.
func parseGrantID(importID string) (client.Grant, error) {
	if strings.HasPrefix(importID, "interval:") {
		encoded, err := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(importID, "interval:"))
		if err != nil {
			return client.Grant{}, fmt.Errorf("decode interval identity: %w", err)
		}
		var grant client.Grant
		if err := json.Unmarshal(encoded, &grant); err != nil {
			return client.Grant{}, fmt.Errorf("decode interval grant: %w", err)
		}
		if !grantScope.MatchString(grant.Scope) || grant.Subject == "" || grant.Attribute == "" || grant.Attribute == "*" || grant.Value != "" || grant.Interval == nil {
			return client.Grant{}, errGrantIDValue
		}
		normalized := grant.Interval.Normalized()
		if err := normalized.Validate(); err != nil {
			return client.Grant{}, err
		}
		grant.Interval = &normalized
		return grant, nil
	}
	parts := strings.Split(importID, "/")
	if len(parts) < grantIDParts {
		return client.Grant{}, fmt.Errorf("the ID %q %w", importID, errGrantIDParts)
	}

	last := len(parts) - 1
	grant := client.Grant{
		Scope:     parts[0],
		Subject:   strings.Join(parts[1:last-1], "/"),
		Attribute: parts[last-1],
		Value:     parts[last],
	}

	if !grantScope.MatchString(grant.Scope) || grant.Subject == "" || grant.Attribute == "" || grant.Value == "" {
		return client.Grant{}, fmt.Errorf("the ID %q %w", importID, errGrantIDValue)
	}

	return grant, nil
}

// grantFromModel reads the grant that the state or the plan describes.
func grantFromModel(model grantModel) client.Grant {
	grant := client.Grant{
		Scope:     model.Scope.ValueString(),
		Subject:   model.Subject.ValueString(),
		Attribute: model.Attribute.ValueString(),
		Value:     model.Value.ValueString(),
	}
	if model.Interval != nil {
		grant.Interval = &client.Interval{Type: model.Interval.Type.ValueString(), Lower: model.Interval.Lower.ValueStringPointer(), Upper: model.Interval.Upper.ValueStringPointer(), Bounds: model.Interval.Bounds.ValueString()}
	}
	return grant
}

// Metadata names the resource with the type name of the provider and the suffix _grant.
func (gr *grantResource) Metadata(_ context.Context, req resource.MetadataRequest, resp *resource.MetadataResponse) {
	resp.TypeName = req.ProviderTypeName + "_grant"
}

// Schema declares the attributes of the grant.
func (gr *grantResource) Schema(_ context.Context, _ resource.SchemaRequest, resp *resource.SchemaResponse) {
	replace := []planmodifier.String{stringplanmodifier.RequiresReplace()}
	notEmpty := []validator.String{stringvalidator.LengthAtLeast(1)}

	resp.Schema = schema.Schema{
		Description: "A grant of the access policy: the subject may read the rows of one value, in a project, a schema or " +
			"a table. " +
			"Attribute `*` with value `*` grants every row in scope. Manage only static grants, such as the grants of service accounts, " +
			"because an application " +
			"that registers its own grants would delete rows that it didn't write.",
		Attributes: map[string]schema.Attribute{
			"interval": schema.SingleNestedAttribute{
				Optional:    true,
				Description: "A numeric or temporal interval, instead of value. Endpoints are precise strings.",
				Attributes: map[string]schema.Attribute{
					"type":   schema.StringAttribute{Required: true, Validators: []validator.String{stringvalidator.OneOf("number", "date", "timestamp", "timestamptz")}, PlanModifiers: replace},
					"lower":  schema.StringAttribute{Optional: true, Validators: notEmpty, PlanModifiers: replace},
					"upper":  schema.StringAttribute{Optional: true, Validators: notEmpty, PlanModifiers: replace},
					"bounds": schema.StringAttribute{Optional: true, Computed: true, Default: stringdefault.StaticString("[]"), Validators: []validator.String{stringvalidator.OneOf("[]", "[)", "(]", "()")}, PlanModifiers: replace},
				},
			},
			"id": schema.StringAttribute{
				Description:   "The scope, the subject, the attribute and the value joined with slashes.",
				Computed:      true,
				PlanModifiers: []planmodifier.String{stringplanmodifier.UseStateForUnknown()},
			},
			"scope": schema.StringAttribute{
				Description: "What the grant covers: `*` for every project, `project`, `project.schema` or " +
					"`project.schema.table`. " +
					"A grant covers its scope and what is below it. Changing it replaces the grant.",
				Required: true,
				Validators: []validator.String{
					stringvalidator.RegexMatches(grantScope, "must be `*`, a project, `project.schema` or `project.schema.table`"),
				},
				PlanModifiers: replace,
			},
			"subject": schema.StringAttribute{
				Description:   "The subject of the token: the value of the claim of the schema. Changing it replaces the grant.",
				Required:      true,
				Validators:    notEmpty,
				PlanModifiers: replace,
			},
			attrAttribute: schema.StringAttribute{
				Description:   "The attribute label. Attribute `*` with value `*` grants every row. Changing it replaces the grant.",
				Required:      true,
				Validators:    notEmpty,
				PlanModifiers: replace,
			},
			"value": schema.StringAttribute{
				Description:   "The exact value. Set value or interval, never both. Changing it replaces the grant.",
				Optional:      true,
				Validators:    notEmpty,
				PlanModifiers: replace,
			},
		},
	}
}

// ValidateConfig requires exactly one permission value and validates typed interval endpoints.
func (gr *grantResource) ValidateConfig(ctx context.Context, req resource.ValidateConfigRequest, resp *resource.ValidateConfigResponse) {
	var raw types.Object
	resp.Diagnostics.Append(req.Config.GetAttribute(ctx, path.Root("interval"), &raw)...)
	if resp.Diagnostics.HasError() || raw.IsUnknown() {
		return
	}
	var model grantModel
	resp.Diagnostics.Append(req.Config.Get(ctx, &model)...)
	if resp.Diagnostics.HasError() || model.Value.IsUnknown() {
		return
	}
	if (model.Interval == nil) == model.Value.IsNull() {
		resp.Diagnostics.AddError("Invalid grant", "Set exactly one of value and interval.")
		return
	}
	if model.Interval != nil {
		if model.Interval.Type.IsUnknown() || model.Interval.Lower.IsUnknown() || model.Interval.Upper.IsUnknown() || model.Interval.Bounds.IsUnknown() {
			return
		}
		if model.Attribute.ValueString() == "*" {
			resp.Diagnostics.AddError("Invalid interval", "A interval needs a non-wildcard attribute.")
			return
		}
		if err := grantFromModel(model).Interval.Validate(); err != nil {
			resp.Diagnostics.AddError("Invalid interval", err.Error())
		}
	}
}

// Configure takes the client that the provider built.
func (gr *grantResource) Configure(_ context.Context, req resource.ConfigureRequest, resp *resource.ConfigureResponse) {
	gr.client = providerClient(req.ProviderData, &resp.Diagnostics)
}

// Create adds the row.
func (gr *grantResource) Create(ctx context.Context, req resource.CreateRequest, resp *resource.CreateResponse) {
	var plan grantModel

	resp.Diagnostics.Append(req.Plan.Get(ctx, &plan)...)

	if resp.Diagnostics.HasError() {
		return
	}

	if (plan.Interval == nil) == plan.Value.IsNull() {
		resp.Diagnostics.AddError("Invalid grant", "Set exactly one of value and interval.")
		return
	}
	grant := grantFromModel(plan)
	id, err := grantID(grant)
	if err != nil {
		resp.Diagnostics.AddError("Invalid grant identity", err.Error())
		return
	}
	err = gr.client.CreateGrant(ctx, grant)
	if err != nil {
		addAPIError(&resp.Diagnostics, "Couldn't create the grant", "create_policy", err)

		return
	}

	plan.ID = types.StringValue(id)
	resp.Diagnostics.Append(resp.State.Set(ctx, plan)...)
}

// Read checks that the row exists, and drops it from the state when it doesn't.
func (gr *grantResource) Read(ctx context.Context, req resource.ReadRequest, resp *resource.ReadResponse) {
	var state grantModel

	resp.Diagnostics.Append(req.State.Get(ctx, &state)...)

	if resp.Diagnostics.HasError() {
		return
	}

	err := client.RetryNoRow(ctx, gr.backoff, func(ctx context.Context) error {
		rows, err := gr.client.ListGrants(ctx, grantFromModel(state))
		if err == nil && len(rows) == 0 {
			err = client.ErrNoRow
		}

		return err
	})

	switch {
	case errors.Is(err, client.ErrNoRow):
		resp.State.RemoveResource(ctx)
	case err != nil:
		addAPIError(&resp.Diagnostics, "Couldn't read the grant", "read_policy", err)
	default:
		resp.Diagnostics.Append(resp.State.Set(ctx, state)...)
	}
}

// Update never runs, because every attribute replaces the row.
func (gr *grantResource) Update(_ context.Context, _ resource.UpdateRequest, resp *resource.UpdateResponse) {
	resp.Diagnostics.AddError(
		"A grant can't change",
		"Every attribute replaces the row. Report this bug to the developers of the provider.",
	)
}

// Delete removes the row.
func (gr *grantResource) Delete(ctx context.Context, req resource.DeleteRequest, resp *resource.DeleteResponse) {
	var state grantModel

	resp.Diagnostics.Append(req.State.Get(ctx, &state)...)

	if resp.Diagnostics.HasError() {
		return
	}

	err := gr.client.DeleteGrant(ctx, grantFromModel(state))
	if err != nil {
		addAPIError(&resp.Diagnostics, "Couldn't delete the grant", "delete_policy", err)
	}
}

// ImportState reads the row by an ID of the form scope/subject/attribute/value.
func (gr *grantResource) ImportState(
	ctx context.Context,
	req resource.ImportStateRequest,
	resp *resource.ImportStateResponse,
) {
	grant, err := parseGrantID(req.ID)
	if err != nil {
		resp.Diagnostics.AddError("Invalid import ID", err.Error())

		return
	}

	resp.Diagnostics.Append(resp.State.SetAttribute(ctx, path.Root("id"), req.ID)...)
	resp.Diagnostics.Append(resp.State.SetAttribute(ctx, path.Root("scope"), grant.Scope)...)
	resp.Diagnostics.Append(resp.State.SetAttribute(ctx, path.Root("subject"), grant.Subject)...)
	resp.Diagnostics.Append(resp.State.SetAttribute(ctx, path.Root("attribute"), grant.Attribute)...)
	if grant.Interval == nil {
		resp.Diagnostics.Append(resp.State.SetAttribute(ctx, path.Root("value"), grant.Value)...)
		resp.Diagnostics.Append(resp.State.SetAttribute(ctx, path.Root("interval"), (*grantIntervalModel)(nil))...)
	} else {
		value := grant.Interval.Normalized()
		resp.Diagnostics.Append(resp.State.SetAttribute(ctx, path.Root("value"), types.StringNull())...)
		resp.Diagnostics.Append(resp.State.SetAttribute(ctx, path.Root("interval"), &grantIntervalModel{Type: types.StringValue(value.Type), Lower: types.StringPointerValue(value.Lower), Upper: types.StringPointerValue(value.Upper), Bounds: types.StringValue(value.Bounds)})...)
	}
}
