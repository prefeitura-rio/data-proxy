local cjson = require("cjson.safe")
local constants = require("proxy.constants")
local helpers = require("tests.unit.helpers")
local parser = require("proxy.parser.main")
local request = require("proxy.request")
local tablex = require("pl.tablex") --[[@as Tablex]]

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
	local payload = helpers.encode_url(assert(cjson.encode(claims)))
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
	{
		name = "refuses repeated snapshots",
		value = { ["X-DuckLake-Snapshot"] = { "1", "2" } },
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

local filter_json = cjson.encode(parser.parse("id=eq.1"))

check("request.make_headers", function(case) return request.make_headers(case.input) end, {
	{
		name = "forwards only the allowed headers",
		input = {
			method = "POST",
			args = "",
			headers_in = { Authorization = "Bearer t", ["X-Not-Allowed"] = "secret" },
		},
		expected = { Authorization = "Bearer t" },
	},
	{
		name = "adds the filter header for a read with a filter",
		input = { method = "GET", args = "id=eq.1", headers_in = { Accept = "text/csv" } },
		expected = { Accept = "text/csv", ["X-DuckLake-Filter"] = filter_json },
	},
	{
		name = "replaces a filter header that the client sent",
		input = { method = "GET", args = "id=eq.1", headers_in = { ["X-DuckLake-Filter"] = "client-value" } },
		expected = { ["X-DuckLake-Filter"] = filter_json },
	},
	{
		name = "does not add the filter header for a write",
		input = { method = "PATCH", args = "id=eq.1", headers_in = {} },
		expected = {},
	},
	{
		name = "does not add the filter header when the query selects every column and has no filter",
		input = { method = "GET", args = "select=*", headers_in = {} },
		expected = {},
	},
	{
		name = "adds the filter header for a read that selects columns",
		input = { method = "GET", args = "select=id", headers_in = {} },
		expected = { ["X-DuckLake-Filter"] = cjson.encode(parser.parse("select=id")) },
	},
	{
		name = "pushes the limit of a GET",
		input = { method = "GET", args = "limit=5", headers_in = {} },
		expected = { ["X-DuckLake-Filter"] = cjson.encode(parser.parse("limit=5", { limit = true })) },
	},
	{
		name = "does not push the limit of a HEAD",
		input = { method = "HEAD", args = "limit=5", headers_in = {} },
		expected = {},
	},
	{
		name = "does not push the limit when the client asks for a count",
		input = { method = "GET", args = "limit=5", headers_in = { Prefer = "count=exact" } },
		expected = { Prefer = "count=exact" },
	},
	{
		name = "does not push the limit when the Prefer header lists a count among other preferences",
		input = { method = "GET", args = "limit=5", headers_in = { Prefer = "tx=commit, count=estimated" } },
		expected = { Prefer = "tx=commit, count=exact" },
	},
	{
		name = "does not push the limit for a range request",
		input = { method = "GET", args = "limit=5", headers_in = { Range = "0-4" } },
		expected = { Range = "0-4" },
	},
	{
		name = "does not push the limit when the client asks for a single object",
		input = {
			method = "GET",
			args = "limit=5",
			headers_in = { Accept = "application/vnd.pgrst.object+json" },
		},
		expected = { Accept = "application/vnd.pgrst.object+json" },
	},
	{ name = "accepts a missing query string", input = { method = "GET", headers_in = {} }, expected = {} },
	{
		name = "asks PostgREST for the exact count when the client asked for a planned one",
		input = { method = "GET", args = "id=gt.1", headers_in = { Prefer = "count=planned" } },
		expected = {
			Prefer = "count=exact",
			["X-DuckLake-Filter"] = cjson.encode(parser.parse("id=gt.1")),
		},
	},
	{
		name = "keeps the other preferences when it replaces an estimated count",
		input = { method = "GET", args = "id=gt.1", headers_in = { Prefer = "tx=commit, count=estimated" } },
		expected = {
			Prefer = "tx=commit, count=exact",
			["X-DuckLake-Filter"] = cjson.encode(parser.parse("id=gt.1")),
		},
	},
	{
		name = "leaves the preference of a write as it is",
		input = { method = "POST", args = "", headers_in = { Prefer = "count=planned" } },
		expected = { Prefer = "count=planned" },
	},
})

check("request.make_headers with an aggregate", function(case) return request.make_headers(case.input) end, {
	{
		name = "adds the aggregate to the filter header for a plain GET",
		input = { method = "GET", uri = "/t", args = "select=a,n:b.sum()", headers_in = {} },
		expected = {
			["X-DuckLake-Filter"] = cjson.encode(parser.parse("select=a,n:b.sum()", { limit = true })),
		},
	},
	{
		name = "does not add the aggregate when the client asks for a count",
		input = { method = "GET", uri = "/t", args = "select=a,n:b.sum()", headers_in = { Prefer = "count=exact" } },
		expected = {
			Prefer = "count=exact",
			["X-DuckLake-Filter"] = cjson.encode(parser.parse("select=a,n:b.sum()")),
		},
	},
})

check("request.aggregate_call", function(case)
	local path, args = request.aggregate_call(case.input, case.filter)
	if path == nil then return nil end
	return path .. "?" .. args
end, {
	{
		name = "gives the function of the table for an aggregate",
		input = { method = "GET", uri = "/people", headers_in = {} },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = "/rpc/agg?table=people",
	},
	{
		name = "gives the function for an Accept header of JSON",
		input = { method = "GET", uri = "/people", headers_in = { Accept = "application/json; charset=utf-8" } },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = "/rpc/agg?table=people",
	},
	{
		name = "gives nothing without a filter",
		input = { method = "GET", uri = "/people", headers_in = {} },
		filter = nil,
		expected = helpers.NULL,
	},
	{
		name = "gives nothing when the filter has no aggregate",
		input = { method = "GET", uri = "/people", headers_in = {} },
		filter = { columns = { "id" } },
		expected = helpers.NULL,
	},
	{
		name = "gives nothing for a HEAD",
		input = { method = "HEAD", uri = "/people", headers_in = {} },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = helpers.NULL,
	},
	{
		name = "gives nothing when the client asks for a count",
		input = { method = "GET", uri = "/people", headers_in = { Prefer = "count=exact" } },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = helpers.NULL,
	},
	{
		name = "gives nothing for a range request",
		input = { method = "GET", uri = "/people", headers_in = { Range = "0-4" } },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = helpers.NULL,
	},
	{
		name = "gives nothing when the client wants CSV",
		input = { method = "GET", uri = "/people", headers_in = { Accept = "text/csv" } },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = helpers.NULL,
	},
	{
		name = "gives nothing for a path below the table",
		input = { method = "GET", uri = "/people/1", headers_in = {} },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = helpers.NULL,
	},
	{
		name = "gives nothing for a path that is not a table name",
		input = { method = "GET", uri = "/rpc", headers_in = {} },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = "/rpc/agg?table=rpc",
	},
	{
		name = "gives the function for a table whose name is as long as PostgreSQL allows",
		input = { method = "GET", uri = "/" .. string.rep("a", 63), headers_in = {} },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = "/rpc/agg?table=" .. string.rep("a", 63),
	},
	{
		name = "gives nothing for a name that holds a character outside a table name",
		input = { method = "GET", uri = "/people%3Bdrop", headers_in = {} },
		filter = { aggregate = { items = { { fn = "count", alias = "count" } } } },
		expected = helpers.NULL,
	},
})

--- Make a read with the given query and headers for the count plan.
---@param args string
---@param headers table<string, string>|nil
---@param overrides table|nil
---@return NgxRequest
local function count_input(args, headers, overrides)
	local input = helpers.request({
		method = "GET",
		uri = "/people",
		args = args,
		headers_in = headers or { Prefer = "count=exact" },
	})
	tablex.update(input, overrides or {})
	return input
end

check(
	"request.count_plan is nil unless the proxy can count in DuckDB",
	function(case) return request.count_plan(case.input) ~= nil end,
	{
		{ name = "plans a read with a limit", input = count_input("limit=20"), expected = true },
		{
			name = "plans a read with a filter, an order and an offset",
			input = count_input("id=gt.5&order=id&limit=20&offset=40"),
			expected = true,
		},
		{
			name = "ignores spaces around the preference",
			input = count_input("limit=20", { Prefer = " count=exact " }),
			expected = true,
		},
		{
			name = "plans a request for JSON",
			input = count_input("limit=20", { Prefer = "count=exact", Accept = "application/json" }),
			expected = true,
		},
		{ name = "keeps a read without a limit", input = count_input("id=gt.5"), expected = false },
		{ name = "keeps a read without a query", input = count_input(""), expected = false },
		{
			name = "keeps a read with a limit that the parser does not read",
			input = count_input("limit=20&limit=30"),
			expected = false,
		},
		{
			name = "plans the planned count, which a function-backed view cannot estimate",
			input = count_input("limit=20", { Prefer = "count=planned" }),
			expected = true,
		},
		{
			name = "plans the estimated count, which a function-backed view cannot estimate",
			input = count_input("limit=20", { Prefer = "count=estimated" }),
			expected = true,
		},
		{
			name = "keeps a count mode that PostgREST does not know",
			input = count_input("limit=20", { Prefer = "count=guessed" }),
			expected = false,
		},
		{
			name = "keeps a count with another preference",
			input = count_input("limit=20", { Prefer = "count=exact, return=minimal" }),
			expected = false,
		},
		{ name = "keeps a read without a preference", input = count_input("limit=20", {}), expected = false },
		{
			name = "keeps a read with a Range header",
			input = count_input("limit=20", { Prefer = "count=exact", Range = "0-4" }),
			expected = false,
		},
		{ name = "keeps a HEAD", input = count_input("limit=20", nil, { method = "HEAD" }), expected = false },
		{
			name = "keeps a request for CSV",
			input = count_input("limit=20", { Prefer = "count=exact", Accept = "text/csv" }),
			expected = false,
		},
		{
			name = "keeps a request for one object",
			input = count_input("limit=20", { Prefer = "count=exact", Accept = "application/vnd.pgrst.object+json" }),
			expected = false,
		},
		{
			name = "keeps a select with an aggregate",
			input = count_input("select=a,n:b.sum()&limit=20"),
			expected = false,
		},
		{
			name = "keeps a path below the table",
			input = count_input("limit=20", nil, { uri = "/people/1" }),
			expected = false,
		},
	}
)

describe("request.count_plan modes", function()
	it("keeps the mode that the client asked for, to report it in Preference-Applied", function()
		assert.same("count=exact", request.count_plan(count_input("limit=20", { Prefer = "count=exact" })).applied)
		assert.same("count=planned", request.count_plan(count_input("limit=20", { Prefer = "count=planned" })).applied)
		assert.same(
			"count=estimated",
			request.count_plan(count_input("limit=20", { Prefer = " count=estimated " })).applied
		)
	end)
end)

describe("request.count_plan", function()
	local plan = assert(request.count_plan(count_input("id=gt.5&order=id.desc&limit=20&offset=40&select=id,name")))

	it(
		"sends the count to the aggregate function of the table",
		function() assert.same({ "/rpc/agg", "table=people" }, { plan.path, plan.args }) end
	)

	it("counts with the filter of the page and no limit, order or columns", function()
		local filter = cjson.decode(plan.count_headers["X-DuckLake-Filter"])

		assert.same(parser.parse("id=gt.5", { limit = true }).where, filter.where)
		assert.same({ items = { { fn = "count", alias = "total" } } }, filter.aggregate)
		assert.is_nil(filter.limit)
		assert.is_nil(filter.order)
		assert.is_nil(filter.columns)
	end)

	it("reads the page with the limit and the offset, and without the preference", function()
		local filter = cjson.decode(plan.page_headers["X-DuckLake-Filter"])

		assert.same(60, filter.limit)
		assert.same({ "id", "name" }, filter.columns)
		assert.is_nil(plan.page_headers.Prefer)
		assert.is_nil(plan.count_headers.Prefer)
	end)

	it("leaves the headers of the original request as they are", function()
		local context = request.make_context(
			count_input("limit=20"),
			{ config = { tables = {}, schemas = {}, disabled_endpoints = {} }, now = 0 }
		)

		assert.same("count=exact", context.headers.Prefer)
		assert.same(plan.path, context.count.path)
		assert.is_nil(context.headers["X-DuckLake-Filter"])
	end)
end)

describe("request.make_headers", function()
	it("does not change the input headers", function()
		local headers_in = { Authorization = "Bearer t", ["X-DuckLake-Filter"] = "client-value" }
		request.make_headers({ method = "GET", args = "id=eq.1", headers_in = headers_in })
		assert.same({ Authorization = "Bearer t", ["X-DuckLake-Filter"] = "client-value" }, headers_in)
	end)

	describe("when a read with a filter is the first call", function()
		---@type string[]
		local forwarded

		before_each(function()
			forwarded = constants.headers.forwarded
			constants.headers.forwarded = { unpack(forwarded) }
		end)

		after_each(function() constants.headers.forwarded = forwarded end)

		it("does not change the list of forwarded headers", function()
			local before = #constants.headers.forwarded
			request.make_headers({ method = "GET", args = "id=eq.1", headers_in = {} })
			assert.equal(before, #constants.headers.forwarded)
		end)

		it("gives the same headers for every read with a filter", function()
			local input = { method = "GET", args = "id=eq.1", headers_in = {} }
			request.make_headers(input)
			assert.same({ ["X-DuckLake-Filter"] = filter_json }, request.make_headers(input))
		end)
	end)
end)

check("request.asks_for_internal_profile", function(case) return request.asks_for_internal_profile(case.headers) end, {
	{ name = "lets a request without a profile pass", headers = {}, expected = false },
	{ name = "lets a data schema pass", headers = { ["Accept-Profile"] = "alpha" }, expected = false },
	{ name = "refuses the console profile on a read", headers = { ["Accept-Profile"] = "console" }, expected = true },
	{ name = "refuses the console profile on a write", headers = { ["Content-Profile"] = "console" }, expected = true },
	{ name = "refuses the config profile on a read", headers = { ["Accept-Profile"] = "config" }, expected = true },
	{ name = "refuses the config profile on a write", headers = { ["Content-Profile"] = "config" }, expected = true },
	{ name = "refuses the access profile on a read", headers = { ["Accept-Profile"] = "access" }, expected = true },
	{ name = "refuses the access profile on a write", headers = { ["Content-Profile"] = "access" }, expected = true },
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
		header = bearer({ sub = "ops", project = "*", role = "dp_operator" }),
		expected = { sub = "ops", schemas = "", project = "*", role = "dp_operator" },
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
		header = "Bearer header.not-json.signature",
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
	{
		name = "is anonymous when the payload is JSON but not an object",
		header = "Bearer header.5.signature",
		expected = { sub = "anon", schemas = "", project = "", role = "" },
	},
})

local cfg = {
	schemas = {},
	tables = { people = { cache_ttl = 42 } },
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
		name = "sets the aggregate path for an aggregate query",
		input = { method = "GET", uri = "/people", args = "select=a,n:b.sum()", headers_in = {} },
		field = "aggregate_args",
		expected = "table=people",
	},
	{
		name = "sets no aggregate path for a query without an aggregate",
		input = { method = "GET", uri = "/people", args = "select=a", headers_in = {} },
		field = "aggregate_path",
		expected = helpers.NULL,
	},
	{
		name = "uses the cache time of the table",
		input = { method = "GET", uri = "/people", headers_in = {}, cache_ttl = "60" },
		field = "cache_ttl",
		expected = "42",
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
		parts.headers =
			{ Range = "items=0-1", Prefer = "count=exact", Accept = "text/csv", ["X-DuckLake-Snapshot"] = "7" }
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
			"7",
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
				"",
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
		{
			name = "the snapshot header",
			change = function(parts) parts.headers["X-DuckLake-Snapshot"] = "7" end,
			not_expected = base,
		},
	})
end)

describe("request.cache_key", function()
	it("is 64 hexadecimal characters", function()
		local key = request.cache_key(key_parts())
		assert.matches("^%x+$", key)
		assert.equal(64, #key)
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
			local identity = request.jwt_identity("Bearer header." .. helpers.encode_url(payload) .. ".signature")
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
