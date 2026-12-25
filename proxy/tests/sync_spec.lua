local helpers = require("tests.helpers")
local sync = require("proxy.sync")

local check = helpers.check(describe, it)

--- A sync.json with one table, people, that has a cache time of 42 seconds.
local PEOPLE_JSON = '{"schemas":{"test":{"tables":[{"name":"project.test.people","cache_ttl":42}]}}}'

--- Write a text to a temporary file.
---@param content string
---@return string path The caller removes the file.
local function temporary_file(content)
	local path = os.tmpname()
	local file = assert(io.open(path, "w"))
	file:write(content)
	file:close()
	return path
end

--- Read sync.json from a temporary file, as the proxy does at start-up.
---@param content string
---@return SyncConfig
local function sync_from(content)
	local path = temporary_file(content)
	local loaded = sync.load(path)
	os.remove(path)
	return loaded
end

check("sync.load", function(case) return sync_from(case.content) end, {
	{
		name = "reads the cache time of a table by its short name",
		content = PEOPLE_JSON,
		expected = {
			tables = { test = { people = { cache_ttl = 42 } } },
			schemas = { test = true },
			disabled_endpoints = {},
		},
	},
	{
		name = "gives empty tables and the default paths for an empty document",
		content = "{}",
		expected = { tables = {}, schemas = {}, disabled_endpoints = {} },
	},
	{
		name = "uses the no-cache paths of the file",
		content = '{"noCachePaths":["/private"]}',
		expected = { tables = {}, schemas = {}, disabled_endpoints = { "/private" } },
	},
	{
		name = "skips a table whose name has no short form",
		content = '{"schemas":{"test":{"tables":[{"name":"project.test.","cache_ttl":42}]}}}',
		expected = { tables = { test = {} }, schemas = { test = true }, disabled_endpoints = {} },
	},
})

check("sync.parse", function(case) return sync.parse(case.content) end, {
	{
		name = "reads the cache time of a table from the text of a document",
		content = PEOPLE_JSON,
		expected = {
			tables = { test = { people = { cache_ttl = 42 } } },
			schemas = { test = true },
			disabled_endpoints = {},
		},
	},
	{
		name = "uses the no-cache paths of the document",
		content = '{"noCachePaths":["/private"]}',
		expected = { tables = {}, schemas = {}, disabled_endpoints = { "/private" } },
	},
	{
		name = "reads the revision of the access policy and the rules",
		content = '{"revision":12}',
		expected = { tables = {}, schemas = {}, disabled_endpoints = {}, revision = 12 },
	},
	{
		name = "reads the scope of each subject",
		content = '{"scopes":{"alice":"9e1c","bob":"9e1c"}}',
		expected = {
			tables = {},
			schemas = {},
			disabled_endpoints = {},
			scopes = { alice = "9e1c", bob = "9e1c" },
		},
	},
	{
		name = "gives nil and a reason for a scope that is not a text",
		content = '{"scopes":{"alice":1}}',
		reason = 'Invalid sync.json: field "scopes"',
	},
	{ name = "gives nil and a reason for text that is not JSON", content = "not json", reason = "Expected" },
	{
		name = "gives nil and a reason that names sync.json for a document that does not match",
		content = '{"noCachePaths":[1]}',
		reason = 'Invalid sync.json: field "noCachePaths"',
	},
})

describe("the document that config.current(query) writes", function()
	-- The file is the golden output of config.current(query) for fixed rows. A pytest case in sync/tests checks that the
	-- database still writes it, so the proxy and the database cannot drift apart.
	local path = "tests/fixtures/console_config.json"

	it("is a document that the proxy takes", function()
		local config = sync.load(path)
		assert.is_not_nil(config)
	end)

	it("gives the cache time of each table by its short name, and none for a table that has no time", function()
		local config = sync.load(path)
		assert.same({
			default__hr = { staff = {} },
			default__sales = { events = {}, orders = { cache_ttl = 60 } },
		}, config.tables)
	end)

	it("carries the revision of the rules and lists the physical names of the schemas", function()
		local config = sync.load(path)
		assert.equal(7, config.revision)
		assert.same({ default__hr = true, default__sales = true }, config.schemas)
	end)
end)

describe("sync module state", function()
	it("loads into the returned value, not into the module", function()
		sync_from(PEOPLE_JSON)
		assert.is_nil(rawget(sync, "tables"))
	end)
end)

check("sync.load errors", function(case)
	local path = case.content and temporary_file(case.content) or "/nonexistent/sync.json"
	local ok, message = pcall(sync.load, path)
	os.remove(path)
	if ok then return true end
	return nil, message
end, {
	{ name = "raises an error for a file that is missing", content = nil, reason = "No such file" },
	{ name = "raises an error for JSON that is not valid", content = "not json", reason = "Expected" },
	{
		name = "raises an error that names sync.json for a document that does not match",
		content = '{"noCachePaths":[1]}',
		reason = 'Invalid sync.json: field "noCachePaths"',
	},
})

local loaded = sync_from(PEOPLE_JSON)

local TWO_SCHEMAS = '{"schemas":{"a":{"tables":[{"name":"p.a.people","cache_ttl":1}]},'
	.. '"b":{"tables":[{"name":"p.b.people","cache_ttl":2},{"name":"p.b.other"}]}}}'

check("sync.table_for", function(case)
	local settings = sync.table_for(case.config or loaded, case.profile or "test", case.uri)
	return settings and settings.cache_ttl
end, {
	{ name = "finds a table by the first path segment", uri = "/people", expected = 42 },
	{ name = "ignores the query string", uri = "/people?id=eq.1", expected = 42 },
	{ name = "ignores deeper path segments", uri = "/people/1", expected = 42 },
	{ name = "gives nil for an unknown table", uri = "/unknown", expected = helpers.NULL },
	{
		name = "gives nil for a schema that has no settings",
		uri = "/people",
		profile = "other",
		expected = helpers.NULL,
	},
	{ name = "gives nil for an empty profile", uri = "/people", profile = "", expected = helpers.NULL },
	{
		name = "keeps the cache time of a table apart in each schema, first schema",
		config = sync.parse(TWO_SCHEMAS),
		profile = "a",
		uri = "/people",
		expected = 1,
	},
	{
		name = "keeps the cache time of a table apart in each schema, second schema",
		config = sync.parse(TWO_SCHEMAS),
		profile = "b",
		uri = "/people",
		expected = 2,
	},
	{
		name = "gives no cache time to a table that sets none, beside a table that sets one",
		config = sync.parse(TWO_SCHEMAS),
		profile = "b",
		uri = "/other",
		expected = helpers.NULL,
	},
})

describe("sync.empty", function()
	it("gives the settings of an empty document", function() assert.same(sync.parse("{}"), sync.empty()) end)

	it("gives a new table on each call, so a caller cannot change the next one", function()
		local first = sync.empty()
		first.tables.sales__orders = { people = { cache_ttl = 1 } }
		assert.same({}, sync.empty().tables)
	end)
end)
