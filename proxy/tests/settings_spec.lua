local helpers = require("tests.helpers")
local settings = require("proxy.settings")

local check = helpers.check(describe, it)

local PEOPLE_JSON = '{"schemas":{"test":{"tables":[{"name":"project.test.people","cache_ttl":42}]}}}'

--- The real shared dictionary of the settings, empty or with the given values.
---@param values table<string, string|number|boolean>|nil
---@return ngx.shared.DICT dict
local function dict_with(values)
	local dict = ngx.shared.proxy_settings
	dict:flush_all()
	for key, value in pairs(values or {}) do
		dict:set(key, value)
	end
	return dict
end

describe("settings.replace", function()
	it("stores the document and the revision and moves the version", function()
		local dict = dict_with()

		settings.replace(dict, PEOPLE_JSON, '"3"')
		settings.replace(dict, PEOPLE_JSON, '"4"')

		assert.same(PEOPLE_JSON, dict:get("document"))
		assert.same('"4"', dict:get("revision"))
		assert.same(2, dict:get("version"))
	end)
end)

--- Read the settings that a worker would use, after the given shared state.
---@param case {stored?: table<string, string|number|boolean>, cache?: SettingsCache}
---@return SyncConfig
local function current_with(case)
	local dict = dict_with(case.stored)
	local cache = case.cache or {}
	return settings.current(dict, cache)
end

check("settings.current", current_with, {
	{
		name = "treats a nonnumeric version as zero",
		stored = { document = PEOPLE_JSON, version = "not a number" },
		cache = { version = 0, value = { tables = {}, schemas = {}, disabled_endpoints = { "/kept" } } },
		expected = { tables = {}, schemas = {}, disabled_endpoints = { "/kept" } },
	},
	{
		name = "rejects a fractional version instead of rounding it to the cached version",
		stored = { document = PEOPLE_JSON, version = 1.5 },
		cache = { version = 1, value = { tables = {}, schemas = {}, disabled_endpoints = { "/kept" } } },
		expected = {
			tables = { test = { people = { cache_ttl = 42 } } },
			schemas = { test = true },
			disabled_endpoints = {},
		},
	},
	{
		name = "gives the defaults for a numeric document",
		stored = { document = 42, version = 1 },
		expected = { tables = {}, schemas = {}, disabled_endpoints = {} },
	},
	{
		name = "gives the defaults for a boolean document",
		stored = { document = true, version = 1 },
		expected = { tables = {}, schemas = {}, disabled_endpoints = {} },
	},
	{
		name = "parses the document when the cached version has no value",
		stored = { document = PEOPLE_JSON, version = 2 },
		cache = { version = 2 },
		expected = {
			tables = { test = { people = { cache_ttl = 42 } } },
			schemas = { test = true },
			disabled_endpoints = {},
		},
	},
	{
		name = "gives the defaults when nothing is stored",
		expected = { tables = {}, schemas = {}, disabled_endpoints = {} },
	},
	{
		name = "gives the defaults when the stored document is not valid",
		stored = { document = "not json", version = 1 },
		expected = { tables = {}, schemas = {}, disabled_endpoints = {} },
	},
	{
		name = "parses the stored document",
		stored = { document = PEOPLE_JSON, version = 1 },
		expected = {
			tables = { test = { people = { cache_ttl = 42 } } },
			schemas = { test = true },
			disabled_endpoints = {},
		},
	},
	{
		name = "parses again when the version moved",
		stored = { document = PEOPLE_JSON, version = 2 },
		cache = { version = 1, value = { tables = {}, schemas = {}, disabled_endpoints = {} } },
		expected = {
			tables = { test = { people = { cache_ttl = 42 } } },
			schemas = { test = true },
			disabled_endpoints = {},
		},
	},
	{
		name = "keeps the parsed settings while the version stays",
		stored = { document = PEOPLE_JSON, version = 2 },
		cache = { version = 2, value = { tables = {}, schemas = {}, disabled_endpoints = { "/kept" } } },
		expected = { tables = {}, schemas = {}, disabled_endpoints = { "/kept" } },
	},
})
