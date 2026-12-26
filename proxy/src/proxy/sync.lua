-- Table settings from proxy configuration: the cache time of each table and the paths that are never cached.

local List = require("pl.List") --[[@as pl.ListClass]]
local cjson = require("cjson.safe")
local constants = require("proxy.constants")
local file = require("pl.file") --[[@as pl.file]]
local regex = require("proxy.regex")
local schemas = require("proxy.schemas.main")
local tablex = require("pl.tablex") --[[@as Tablex]]

--- Functions that read proxy configuration.
---@class SyncModule
local sync = {}

--- Turn the text of a proxy configuration into the table settings that the proxy uses.
--- The function gives nil and a reason for text that is not valid JSON or does not match
--- schemas.sync_document. This way the proxy never takes settings that it cannot use.
---@param text string The text of proxy configuration.
---@return SyncConfig|nil config nil if the text is not valid.
---@return string|nil reason Why the text is not valid.
function sync.parse(text)
	local decoded, decode_error = cjson.decode(text)
	if decoded == nil then return nil, decode_error end

	local document, schema_error = schemas.sync_document:validate(decoded)
	if document == nil then return nil, "Invalid sync.json: " .. tostring(schema_error) end

	---@type table<string, table<string, TableSettings>>
	local tables = {}
	---@type table<string, boolean>
	local names = {}

	tablex.foreach(document.schemas or {}, function(schema, name)
		names[name] = true
		tables[name] = {}
		List(schema.tables or {}):foreach(function(config)
			local short_name = config.name:match(regex.table_name)
			if short_name then tables[name][short_name] = { cache_ttl = config.cache_ttl } end
		end)
	end)

	return {
		tables = tables,
		schemas = names,
		disabled_endpoints = document.noCachePaths or constants.disabled_endpoints,
		revision = document.revision,
		scopes = document.scopes,
	}
end

--- Give the settings of an empty proxy configuration, for a worker that has no valid document yet.
--- The function builds a new table on each call, so no caller shares it.
---
--- ```lua
--- sync.empty()  --> { tables = {}, schemas = {}, disabled_endpoints = {} }
--- ```
---@return SyncConfig config
function sync.empty() return { tables = {}, schemas = {}, disabled_endpoints = constants.disabled_endpoints } end

--- Read proxy configuration from a file and return the table settings that the proxy uses.
--- The function raises an error if the file cannot be opened or the text is not valid.
---@param path string Path of sync.json, for example /config/sync.json.
---@return SyncConfig
function sync.load(path)
	local content, read_error = file.read(path)
	if content == nil then error(read_error) end

	local config, reason = sync.parse(content)
	if config == nil then error(reason) end
	return config
end

--- Find the settings of the table in a request path, in the schema of the request. Two schemas can have a table
--- of the same name, so each schema keeps its own settings.
---
--- ```lua
--- sync.table_for(cfg, "sales__orders", "/people?id=eq.1")  --> cfg.tables.sales__orders.people
--- sync.table_for(cfg, "sales__orders", "/people/1")        --> cfg.tables.sales__orders.people
--- sync.table_for(cfg, "sales__orders", "/unknown")         --> nil
--- sync.table_for(cfg, "other", "/people")                  --> nil
--- ```
---@param cfg SyncConfig
---@param profile string The physical name of the schema, `project__schema`.
---@param uri string Request path.
---@return TableSettings|nil settings nil if the table has no settings.
function sync.table_for(cfg, profile, uri)
	local short_name = uri:match(regex.table_path)
	local schema_tables = cfg.tables[profile]
	return short_name and schema_tables and schema_tables[short_name]
end

return sync
