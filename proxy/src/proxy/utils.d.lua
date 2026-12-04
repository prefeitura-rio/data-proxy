---@meta

--- Entries with a text name and a text value, for example HTTP headers. A name without a value has nil.
---@alias HeaderMap table<string, string>

--- Raw HTTP fields can contain repeated values.
---@alias RawHeaderMap table<string, string|string[]>

--- Path prefixes, for example { "/access_policy" }.
---@alias PathPrefixes string[]

--- Penlight copy signature for the plain records used by this proxy.
--- Metatable-backed objects need their own copy operation.
---@class Tablex: pl.tablex
local tablex = {}

--- A shallow copy preserves the record shape of its input.
---@generic T: table
---@param source T
---@return T
function tablex.copy(source) end
