-- Scope claims belong to one project. The project * belongs to a role that reaches every project. Standard JWT claims remain allowed.

local types = (require("tableshape") --[[@as tableshape]]).types

local schema = types.one_of({ "*" }) + types.pattern("^[a-z][a-z0-9_]*$") + types.pattern("^[a-z][a-z0-9_]*:%*$")

return {
	sub = types.string:is_optional(),
	preferred_username = types.string:is_optional(),
	project = types.one_of({ "*" }) + types.pattern("^[a-z][a-z0-9]*$"),
	schemas = types.array_of(schema),
	projects = types.null,
	role = types.string:is_optional(),
}
