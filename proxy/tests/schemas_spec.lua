local cjson = require("cjson.safe")
local helpers = require("tests.helpers")
local schemas = require("proxy.schemas.main")
local tablex = require("pl.tablex") --[[@as Tablex]]

local check = helpers.check(describe, it)

--- The names of a table, in order, so the names of two tables can be compared.
---@param source table<string, tableshape.Type<unknown>>
---@return string[]
local function sorted_names(source)
	---@type string[]
	local names = {}

	for name in pairs(source) do
		names[#names + 1] = name
	end

	table.sort(names)
	return names
end

--- A sync.json with one schema, s, that holds the given tables.
---@param tables table[]
---@return table
local function sync_json(tables) return { schemas = { s = { tables = tables } } } end

local required = {
	redis_host = "redis",
	postgrest = "http://postgrest",
}

--- The text of the required variables, with the changes of the case.
---@param changes table<string, string|false>|nil A false removes the variable.
---@return table<string, string>
local function configure_variables(changes)
	---@type table<string, string>
	local text = tablex.copy(required)

	for name, value in pairs(changes or {}) do
		text[name] = value or nil
	end

	return text
end

check("schemas.cached_entry", function(case) return schemas.cached_entry:validate(case.value) end, {
	{
		name = "accepts headers",
		valid = true,
		value = { body = "[1]", headers = { ["X-Source"] = "ducklake" } },
	},
	{
		name = "accepts a field that the schema does not name",
		valid = true,
		value = { body = "[1]", extra = 1 },
	},
	{ name = "rejects a body that is not a text", value = { body = 1 }, reason = 'field "body"' },
	{ name = "rejects a missing body", value = { headers = {} }, reason = 'field "body"' },
	{ name = "rejects a header that is a number", value = { body = "x", headers = { a = 1 } }, reason = "headers" },
	{
		name = "rejects JSON null headers",
		value = { body = "x", headers = cjson.null },
		reason = 'field "headers"',
	},
})

check("schemas.sync_document", function(case) return schemas.sync_document:validate(case.value) end, {
	{
		name = "accepts paths and tables",
		valid = true,
		value = {
			noCachePaths = { "/private" },
			schemas = { sales = { tables = { { name = "project.sales.orders", cache_ttl = 60 } } } },
		},
	},
	{
		name = "accepts a field that the schema does not name",
		valid = true,
		value = { other = true, schemas = { sales = { x = 1 } } },
	},
	{ name = "accepts a table without cache_ttl", valid = true, value = sync_json({ { name = "p.s.t" } }) },
	{ name = "accepts a revision", valid = true, value = { revision = 3 } },
	{ name = "rejects a revision that is not a whole number", value = { revision = "3" }, reason = 'field "revision"' },
	{ name = "rejects a path that is not a text", value = { noCachePaths = { 1 } }, reason = 'field "noCachePaths"' },
	{ name = "rejects a table without a name", value = sync_json({ {} }), reason = "name" },
	{ name = "rejects an empty name", value = sync_json({ { name = "" } }), reason = "name" },
	{
		name = "rejects a negative cache_ttl",
		value = sync_json({ { name = "t", cache_ttl = -1 } }),
		reason = 'field "cache_ttl"',
	},
	{
		name = "rejects a cache_ttl that is not a whole number",
		value = sync_json({ { name = "t", cache_ttl = 1.5 } }),
		reason = 'field "cache_ttl"',
	},
	{ name = "rejects a schema that is not an object", value = { schemas = { s = "x" } }, reason = "expected type" },
})

check("schemas.jwt_claims", function(case) return schemas.jwt_claims:validate(case.value) end, {
	{
		name = "accepts project-bound scope",
		valid = true,
		value = { project = "sales", schemas = { "orders" }, sub = "id", preferred_username = "ana" },
	},
	{ name = "accepts an empty schema list", valid = true, value = { project = "sales", schemas = {} } },
	{
		name = "accepts standard JWT claims",
		valid = true,
		value = { project = "sales", schemas = { "*" }, iss = "keycloak" },
	},
	{ name = "accepts scoped row wildcards", valid = true, value = { project = "sales", schemas = { "orders:*" } } },
	{ name = "rejects missing project", value = { schemas = { "orders" } }, reason = 'field "project"' },
	{ name = "rejects an empty project", value = { project = "", schemas = {} }, reason = 'field "project"' },
	{ name = "rejects a project array", value = { project = { "sales" }, schemas = {} }, reason = 'field "project"' },
	{
		name = "rejects unsupported scope fields",
		value = { project = "sales", schemas = {}, projects = { "sales" } },
		reason = 'field "projects"',
	},
	{ name = "accepts the project * of an operator", valid = true, value = { project = "*", schemas = { "*" } } },
	{
		name = "rejects a project that mixes a name and a wildcard",
		value = { project = "sales*", schemas = {} },
		reason = 'field "project"',
	},
	{ name = "rejects schemas as text", value = { project = "sales", schemas = "orders" }, reason = 'field "schemas"' },
	{
		name = "rejects qualified schemas",
		value = { project = "sales", schemas = { "other.orders" } },
		reason = 'field "schemas"',
	},
	{ name = "rejects a numeric schema", value = { project = "sales", schemas = { 1 } }, reason = 'field "schemas"' },
	{
		name = "rejects a numeric subject",
		value = { project = "sales", schemas = {}, sub = 1 },
		reason = 'field "sub"',
	},
})

check("schemas.config rejects", function(case) return schemas.config:validate(configure_variables(case.changes)) end, {
	{ name = "rejects a ttl that is not a number", changes = { cache_ttl = "abc" }, reason = 'field "cache_ttl"' },
	{ name = "rejects a ttl in hexadecimal", changes = { cache_ttl = "0x10" }, reason = 'field "cache_ttl"' },
	{ name = "rejects a ttl that is not whole", changes = { cache_ttl = "1.5" }, reason = 'field "cache_ttl"' },
	{ name = "rejects a negative ttl", changes = { cache_ttl = "-1" }, reason = 'field "cache_ttl"' },
	{ name = "rejects port 0", changes = { redis_port = "0" }, reason = 'field "redis_port"' },
	{ name = "rejects a port over 65535", changes = { redis_port = "70000" }, reason = 'field "redis_port"' },
	{ name = "rejects a negative database", changes = { redis_database = "-1" }, reason = 'field "redis_database"' },
	{ name = "rejects an empty host", changes = { redis_host = "" }, reason = 'field "redis_host"' },
	{ name = "rejects a missing host", changes = { redis_host = false }, reason = 'field "redis_host"' },
	{ name = "rejects a missing URL", changes = { postgrest = false }, reason = 'field "postgrest"' },
	{
		name = "rejects a refresh time of 0",
		changes = { config_refresh_seconds = "0" },
		reason = 'field "config_refresh_seconds"',
	},
	{ name = "rejects an empty console URL", changes = { config_url = "" }, reason = 'field "config_url"' },
})

describe("schemas.config", function()
	it("gives every field of the Config type, and only those", function()
		---@type table<string, string>
		local full_text = {
			cache_ttl = "60",
			max_body = "1000",
			redis_host = "redis",
			redis_port = "6380",
			redis_database = "2",
			redis_password = "secret",
			postgrest = "http://postgrest",
			max_inflight = "64",
			config_url = "http://console/config/sync.json",
			config_refresh_seconds = "30",
		}
		---@type Config
		local expected = {
			cache_ttl = 60,
			max_body = 1000,
			redis_host = "redis",
			redis_port = 6380,
			redis_database = 2,
			redis_password = "secret",
			postgrest = "http://postgrest",
			max_inflight = 64,
			config_url = "http://console/config/sync.json",
			config_refresh_seconds = 30,
		}

		assert.same(expected, schemas.config:validate(full_text))
		assert.same(sorted_names(expected), sorted_names(schemas.config.fields))
	end)

	it("applies the defaults", function()
		local config = assert(schemas.config:validate(configure_variables()))
		assert.same(300, config.cache_ttl)
		assert.same(262144, config.max_body)
		assert.same(6379, config.redis_port)
		assert.same(1, config.redis_database)
		assert.is_nil(config.redis_password)
		assert.same(0, config.max_inflight)
		assert.is_nil(config.config_url)
		assert.same(60, config.config_refresh_seconds)
	end)

	it("does not change the text that it reads", function()
		local text = configure_variables({ cache_ttl = "60" })
		schemas.config:validate(text)
		assert.same(configure_variables({ cache_ttl = "60" }), text)
	end)
end)
