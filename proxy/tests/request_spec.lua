local cjson = require("cjson.safe")
local helpers = require("tests.helpers")
local request = require("proxy.request")

local check = helpers.check(describe, it)

--- A bearer header whose payload is the given claims, in base64url, as a real JWT has it.
---@param claims table
---@return string
local function bearer(claims)
	if claims.project == nil and claims.projects == nil then claims.project = "default" end
	if claims.schemas == nil then claims.schemas = cjson.empty_array end
	if type(claims.schemas) == "table" and next(claims.schemas) == nil then
		setmetatable(claims.schemas, cjson.array_mt)
	end
	local payload = helpers.base64url(assert(cjson.encode(claims)))
	return "Bearer header." .. payload .. ".signature"
end

check("request.normalize_headers", function(case) return request.normalize_headers(case.value) end, {
	{
		name = "keeps one Accept value",
		value = { Accept = "application/json" },
		expected = { Accept = "application/json" },
	},
	{
		name = "joins repeated Accept values",
		value = { Accept = { "application/json", "text/csv" } },
		expected = { Accept = "application/json, text/csv" },
	},
	{
		name = "joins repeated preferences",
		value = { Prefer = { "count=exact", "tx=commit" } },
		expected = { Prefer = "count=exact, tx=commit" },
	},
	{
		name = "accepts a singleton array",
		value = { Authorization = { "Bearer token" } },
		expected = { Authorization = "Bearer token" },
	},
	{
		name = "refuses repeated authorization",
		value = { Authorization = { "Bearer one", "Bearer two" } },
		expected = helpers.NULL,
	},
	{
		name = "refuses repeated profiles",
		value = { ["Accept-Profile"] = { "default__test", "console" } },
		expected = helpers.NULL,
	},
	{ name = "refuses repeated ranges", value = { Range = { "0-1", "2-3" } }, expected = helpers.NULL },
	{ name = "ignores unforwarded headers", value = { Other = { "one", "two" } }, expected = {} },
	{ name = "reads lowercase header names", value = { accept = "text/csv" }, expected = { Accept = "text/csv" } },
})

check("request.normalize_accept", function(case) return request.normalize_accept(case.value) end, {
	{ name = "keeps a plain media type", value = "text/csv", expected = "text/csv" },
	{ name = "removes parameters", value = "application/json; charset=utf-8", expected = "application/json" },
	{ name = "uses the first media range", value = "text/csv, application/json;q=0.9", expected = "text/csv" },
	{ name = "makes lower case and trims", value = "  Application/JSON ", expected = "application/json" },
	{ name = "uses the default for */*", value = "*/*", expected = "application/json" },
	{ name = "uses the default for an empty value", value = "", expected = "application/json" },
	{ name = "uses the default for a missing value", value = nil, expected = "application/json" },
})

check("request.asks_for_internal_profile", function(case) return request.asks_for_internal_profile(case.headers) end, {
	{ name = "lets a request without a profile pass", headers = {}, expected = false },
	{ name = "lets a data schema pass", headers = { ["Accept-Profile"] = "alpha" }, expected = false },
	{ name = "refuses the console profile on a read", headers = { ["Accept-Profile"] = "console" }, expected = true },
	{ name = "refuses the console profile on a write", headers = { ["Content-Profile"] = "console" }, expected = true },
	{ name = "refuses the config profile on a read", headers = { ["Accept-Profile"] = "config" }, expected = true },
	{ name = "refuses the config profile on a write", headers = { ["Content-Profile"] = "config" }, expected = true },
	{ name = "refuses the access profile on a read", headers = { ["Accept-Profile"] = "access" }, expected = true },
	{ name = "refuses the access profile on a write", headers = { ["Content-Profile"] = "access" }, expected = true },
	{ name = "refuses the syncs profile on a read", headers = { ["Accept-Profile"] = "syncs" }, expected = true },
	{ name = "refuses the api profile on a read", headers = { ["Accept-Profile"] = "api" }, expected = true },
	{ name = "refuses the syncs profile on a write", headers = { ["Content-Profile"] = "syncs" }, expected = true },
})

check("request.jwt_identity", function(case) return request.jwt_identity(case.header) end, {
	{
		name = "uses preferred_username first",
		header = bearer({ preferred_username = "alice", sub = "x" }),
		expected = { sub = "alice", schemas = "", project = "default", role = "" },
	},
	{
		name = "uses sub when there is no preferred_username",
		header = bearer({ sub = "bob" }),
		expected = { sub = "bob", schemas = "", project = "default", role = "" },
	},
	{
		name = "joins a schemas array with commas",
		header = bearer({ sub = "bob", schemas = { "a", "b" } }),
		expected = { sub = "bob", schemas = "a,b", project = "default", role = "" },
	},
	{
		name = "rejects a project array",
		header = bearer({ sub = "bob", project = { "sales:*", "hr" } }),
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
	{
		name = "keeps a project text",
		header = bearer({ sub = "bob", project = "sales" }),
		expected = { sub = "bob", schemas = "", project = "sales", role = "" },
	},
	{
		name = "keeps the project * of an operator",
		header = bearer({ sub = "ops", project = "*", role = "dp_platform" }),
		expected = { sub = "ops", schemas = "", project = "*", role = "dp_platform" },
	},
	{
		name = "rejects a project that mixes a wildcard and a name",
		header = bearer({ sub = "bob", project = "sales*" }),
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
	{
		name = "rejects a schemas text",
		header = bearer({ sub = "bob", schemas = "a" }),
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
	{
		name = "keeps the role claim",
		header = bearer({ sub = "bob", role = "dp_admin" }),
		expected = { sub = "bob", schemas = "", project = "default", role = "dp_admin" },
	},
	{
		name = "ignores a claim that it does not read",
		header = bearer({ sub = "bob", role = "dp_api", permissions = { "read_api" } }),
		expected = { sub = "bob", schemas = "", project = "default", role = "dp_api" },
	},
	{
		name = "is anonymous if sub is not a text",
		header = bearer({ sub = 5 }),
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
	{
		name = "is anonymous without a header",
		header = nil,
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
	{
		name = "is anonymous for a header that is not a bearer token",
		header = "Basic abc",
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
	{
		name = "is anonymous when the payload is not JSON",
		header = "Bearer header." .. helpers.base64url("not json") .. ".signature",
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
	{
		name = "is anonymous when the payload is JSON but not an object",
		header = "Bearer header." .. helpers.base64url("5") .. ".signature",
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
})

local cfg = {
	schemas = {},
	tables = { sales__orders = { people = { cache_ttl = 42 } } },
	disabled_endpoints = { "/private" },
	revision = 9,
	scopes = { alice = "9e1c" },
}
--- Make the context of one request with the config and the fixed clock of the cases.
---@param input table
---@return RequestContext
local function make_context(input) return request.make_context(helpers.request(input), { config = cfg, now = 1234.5 }) end

check("request.make_context", function(case) return make_context(case.input)[case.field] end, {
	{
		name = "preserves an aggregate query",
		input = { method = "GET", uri = "/people", args = "select=a,n:b.sum()", headers_in = {} },
		field = "args",
		expected = "select=a,n:b.sum()",
	},
	{
		name = "uses the cache time of the table in the schema of the request",
		input = {
			method = "GET",
			uri = "/people",
			headers_in = { ["Accept-Profile"] = "sales__orders" },
			cache_ttl = "60",
		},
		field = "cache_ttl",
		expected = "42",
	},
	{
		name = "uses the nginx cache time for a table of the same name in another schema",
		input = {
			method = "GET",
			uri = "/people",
			headers_in = { ["Accept-Profile"] = "hr__staff" },
			cache_ttl = "60",
		},
		field = "cache_ttl",
		expected = "60",
	},
	{
		name = "uses the nginx cache time for a request without a profile",
		input = { method = "GET", uri = "/people", headers_in = {}, cache_ttl = "60" },
		field = "cache_ttl",
		expected = "60",
	},
	{
		name = "uses the nginx cache time for a table without settings",
		input = { method = "GET", uri = "/other", headers_in = {}, cache_ttl = "60" },
		field = "cache_ttl",
		expected = "60",
	},
	{
		name = "gives an empty cache time when nothing sets it",
		input = { method = "GET", uri = "/other", headers_in = {} },
		field = "cache_ttl",
		expected = "",
	},
	{
		name = "copies the policy generation from the nginx request",
		input = { method = "GET", uri = "/other", headers_in = {}, generation = 5 },
		field = "generation",
		expected = 5,
	},
	{
		name = "copies the data generation from the nginx request",
		input = { method = "GET", uri = "/other", headers_in = {}, data_generation = 4 },
		field = "data_generation",
		expected = 4,
	},
	{
		name = "copies the revision of the access policy and the rules from the settings",
		input = { method = "GET", uri = "/other", headers_in = {} },
		field = "revision",
		expected = 9,
	},
	{
		name = "uses the time that the caller gives",
		input = { method = "GET", uri = "/other", headers_in = {} },
		field = "started",
		expected = 1234.5,
	},
	{
		name = "uses the disabled endpoints of the configuration",
		input = { method = "GET", uri = "/other", headers_in = {} },
		field = "disabled_endpoints",
		expected = { "/private" },
	},
	{
		name = "reads max_body as a number, or 0 if it is not a number",
		input = { method = "GET", uri = "/other", headers_in = {}, max_body = "bad" },
		field = "max_body",
		expected = 0,
	},
	{
		name = "copies the PostgREST address from the nginx request",
		input = { method = "GET", uri = "/other", headers_in = {}, postgrest = "http://postgrest" },
		field = "postgrest",
		expected = "http://postgrest",
	},
	{
		name = "gives the scope of a subject that the configuration lists",
		input = {
			method = "GET",
			uri = "/other",
			headers_in = { Authorization = bearer({ preferred_username = "alice", role = "dp_api" }) },
		},
		field = "scope",
		expected = "9e1c",
	},
	{
		name = "gives no scope to a subject that the configuration does not list",
		input = {
			method = "GET",
			uri = "/other",
			headers_in = { Authorization = bearer({ preferred_username = "carol", role = "dp_api" }) },
		},
		field = "scope",
		expected = helpers.NULL,
	},
	{
		name = "gives no scope to a request without a token",
		input = { method = "GET", uri = "/other", headers_in = {} },
		field = "scope",
		expected = helpers.NULL,
	},
	{
		name = "reads the Accept-Profile header",
		input = { method = "GET", uri = "/other", headers_in = { ["Accept-Profile"] = "public" } },
		field = "profile",
		expected = "public",
	},
})

--- A request identity with every field set. Each case changes one field.
---@return CacheKeyParts
local function key_parts()
	return {
		method = "GET",
		uri = "/t",
		args = "id=eq.1",
		sub = "user",
		schemas = "test",
		project = "sales",
		role = "dp_api",
		profile = "test",
		generation = 0,
		data_generation = 0,
		revision = 0,
		headers = {},
	}
end

describe("request.cache_identity", function()
	--- The identity of the same request with one field changed.
	---@param change fun(parts: CacheKeyParts)
	---@return string[]
	local function identity_with(change)
		local parts = key_parts()
		change(parts)
		return request.cache_identity(parts)
	end

	it("lists the values in the order of the key format", function()
		local parts = key_parts()
		parts.headers = { Range = "items=0-1", Prefer = "count=exact", Accept = "text/csv" }
		assert.same({
			"GET",
			"/t",
			"id=eq.1",
			"sub:user",
			"test",
			"sales",
			"test",
			"items=0-1",
			"count=exact",
			"text/csv",
			"0",
			"dp_api",
			"0",
			"0",
		}, request.cache_identity(parts))
	end)

	it(
		"uses empty texts and the default media type for missing headers",
		function()
			assert.same({
				"GET",
				"/t",
				"id=eq.1",
				"sub:user",
				"test",
				"sales",
				"test",
				"",
				"",
				"application/json",
				"0",
				"dp_api",
				"0",
				"0",
			}, request.cache_identity(key_parts()))
		end
	)

	it("is the same when the Accept header means the same media type", function()
		local plain = identity_with(function(parts) parts.headers.Accept = "application/json" end)
		local noisy = identity_with(function(parts) parts.headers.Accept = "Application/JSON; charset=utf-8" end)
		assert.same(plain, noisy)
	end)

	local base = request.cache_identity(key_parts())

	it(
		"names the subject by its grants when the subject has a scope, so subjects with equal grants share an entry",
		function()
			local alice = identity_with(function(parts)
				parts.sub = "alice"
				parts.scope = "9e1c"
			end)
			local bob = identity_with(function(parts)
				parts.sub = "bob"
				parts.scope = "9e1c"
			end)
			assert.same(alice, bob)
			assert.equal("scope:9e1c", alice[4])
		end
	)

	it("keeps a subject without a scope apart from every other subject", function()
		local alice = identity_with(function(parts) parts.sub = "alice" end)
		local bob = identity_with(function(parts) parts.sub = "bob" end)
		assert.is_not.same(alice, bob)
	end)

	it("does not let a subject that is named like a scope read the entries of that scope", function()
		local scoped = identity_with(function(parts) parts.scope = "9e1c" end)
		local named = identity_with(function(parts) parts.sub = "9e1c" end)
		assert.is_not.same(scoped, named)
	end)

	check("request.cache_identity changes", function(case)
		local parts = key_parts()
		case.change(parts)
		return request.cache_identity(parts)
	end, {
		{ name = "the method", change = function(parts) parts.method = "HEAD" end, not_expected = base },
		{ name = "the path", change = function(parts) parts.uri = "/other" end, not_expected = base },
		{ name = "the query", change = function(parts) parts.args = "id=eq.2" end, not_expected = base },
		{ name = "the user", change = function(parts) parts.sub = "other" end, not_expected = base },
		{ name = "the scope", change = function(parts) parts.scope = "9e1c" end, not_expected = base },
		{ name = "the schemas", change = function(parts) parts.schemas = "other" end, not_expected = base },
		{ name = "the project", change = function(parts) parts.project = "other" end, not_expected = base },
		{
			name = "the role",
			change = function(parts) parts.role = "dp_admin" end,
			not_expected = base,
		},
		{ name = "the profile", change = function(parts) parts.profile = "other" end, not_expected = base },
		{ name = "the policy generation", change = function(parts) parts.generation = 1 end, not_expected = base },
		{
			name = "the data generation of the schema",
			change = function(parts) parts.data_generation = 1 end,
			not_expected = base,
		},
		{
			name = "the revision of the access policy and the rules",
			change = function(parts) parts.revision = 1 end,
			not_expected = base,
		},
		{
			name = "the Range header",
			change = function(parts) parts.headers.Range = "items=0-1" end,
			not_expected = base,
		},
		{
			name = "the Prefer header",
			change = function(parts) parts.headers.Prefer = "count=exact" end,
			not_expected = base,
		},
		{
			name = "the Accept media type",
			change = function(parts) parts.headers.Accept = "text/csv" end,
			not_expected = base,
		},
	})
end)

describe("request.cache_key", function()
	-- The SHA-256 of the JSON list that request.cache_identity gives for key_parts(). A change of the key format
	-- changes this value, and makes every cached answer unreachable.
	local EXPECTED = "03665349aba51ae7b3f6be503d45972511cacd18821323eb0d82643432dae327"

	it(
		"is the fixed digest of the identity of a fixed request",
		function() assert.equal(EXPECTED, request.cache_key(key_parts())) end
	)

	it(
		"is the same for the same request",
		function() assert.equal(request.cache_key(key_parts()), request.cache_key(key_parts())) end
	)

	for name, change in pairs({
		["the method"] = function(parts) parts.method = "HEAD" end,
		["the path"] = function(parts) parts.uri = "/other" end,
		["the query"] = function(parts) parts.args = "id=eq.2" end,
		["the user"] = function(parts) parts.sub = "other" end,
		["the project"] = function(parts) parts.project = "other" end,
		["the role"] = function(parts) parts.role = "dp_admin" end,
		["the profile"] = function(parts) parts.profile = "other" end,
		["the policy generation"] = function(parts) parts.generation = 1 end,
		["the data generation"] = function(parts) parts.data_generation = 1 end,
		["the revision"] = function(parts) parts.revision = 1 end,
		["the Prefer header"] = function(parts) parts.headers.Prefer = "count=exact" end,
	}) do
		it("changes with " .. name, function()
			local parts = key_parts()
			change(parts)
			assert.is_not.equal(EXPECTED, request.cache_key(parts))
		end)
	end

	it("does not let a subject that is named like a scope share the key of that scope", function()
		local scoped = key_parts()
		scoped.scope = "9e1c"
		local named = key_parts()
		named.sub = "9e1c"
		assert.is_not.equal(request.cache_key(scoped), request.cache_key(named))
	end)
end)

local SCHEMAS = { sales__orders = true, default__legacy = true }

check("request.route", function(case) return request.route(case.uri, case.known or SCHEMAS) end, {
	{
		name = "gives the profile and the path of a table",
		uri = "/sales/orders/people",
		expected = { profile = "sales__orders", path = "/people" },
	},
	{
		name = "keeps the rest of the path, and an RPC path with it",
		uri = "/sales/orders/rpc/people_agg",
		expected = { profile = "sales__orders", path = "/rpc/people_agg" },
	},
	{
		name = "gives the root path for a schema alone",
		uri = "/sales/orders",
		expected = { profile = "sales__orders", path = "/" },
	},
	{
		name = "gives the root path for a schema with a slash",
		uri = "/sales/orders/",
		expected = { profile = "sales__orders", path = "/" },
	},
	{
		name = "names the project default like any other",
		uri = "/default/legacy/people",
		expected = { profile = "default__legacy", path = "/people" },
	},
	{
		name = "gives nil for a schema that the configuration does not list",
		uri = "/sales/other/people",
		expected = helpers.NULL,
	},
	{
		name = "gives nil for a project that the configuration does not list",
		uri = "/hr/orders/people",
		expected = helpers.NULL,
	},
	{ name = "gives nil for a path with one segment", uri = "/people", expected = helpers.NULL },
	{ name = "gives nil for the root", uri = "/", expected = helpers.NULL },
	{
		name = "gives nil for a reserved project, also when a schema has its name",
		uri = "/console/orders/people",
		known = { console__orders = true },
		expected = helpers.NULL,
	},
	{
		name = "gives nil for the project access",
		uri = "/access/policy/people",
		known = { access__policy = true },
		expected = helpers.NULL,
	},
	{
		name = "gives nil for the project schemas",
		uri = "/schemas/orders/people",
		known = { schemas__orders = true },
		expected = helpers.NULL,
	},
	{
		name = "gives nil for a schema name that is cut by a character that is not part of it",
		uri = "/sales/orders-x/people",
		expected = helpers.NULL,
	},
	{
		name = "gives nil when the configuration lists no schema",
		uri = "/sales/orders/people",
		known = {},
		expected = helpers.NULL,
	},
	{
		name = "gives nil for a physical name in the first segment",
		uri = "/sales__orders/people",
		known = { sales__orders = true },
		expected = helpers.NULL,
	},
})

describe("project-bound token identity", function()
	for _, case in ipairs({
		{ name = "accepts an empty schema array", schemas = "[]", project = "alpha" },
		{ name = "rejects an empty schema object", schemas = "{}", project = "" },
	}) do
		it(case.name, function()
			local payload = string.format('{"role":"dp_admin","project":"alpha","schemas":%s}', case.schemas)
			local identity = request.jwt_identity("Bearer header." .. helpers.base64url(payload) .. ".signature")
			assert.same(case.project, identity.project)
		end)
	end
	it("keeps the project and short schemas", function()
		local identity =
			request.jwt_identity(bearer({ project = "alpha", schemas = { "orders" }, sub = "ana", role = "dp_api" }))
		assert.same("alpha", identity.project)
		assert.same("orders", identity.schemas)
	end)
	it("separates project in cache identity", function()
		local one = helpers.context({ project = "alpha" })
		local two = helpers.context({ project = "beta" })
		assert.is_not.same(request.cache_identity(one), request.cache_identity(two))
	end)
end)
