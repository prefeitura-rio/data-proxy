-- Format and write one log line for each request event: a message, then name=value pairs.

local List = require("pl.List") --[[@as pl.ListClass]]
local constants = require("proxy.constants")

--- Functions that format and write log lines.
---@class Log
local log = {}

--- Render each listed field that has a value as one name=value text, in the order of the names.
---
--- ```lua
--- log.render_fields({ status = 200, bytes = 5 }, { "status", "source", "bytes" })  --> { "status=200", "bytes=5" }
--- ```
---@param fields table<string, string|number|nil> Field values.
---@param names string[] Names of the fields to show, in order.
---@return pl.List<string> texts
function log.render_fields(fields, names)
	---@type pl.List<string>
	local rendered = List()
	for _, name in ipairs(names) do
		local value = fields[name]
		if value ~= nil then rendered:append(name .. "=" .. value) end
	end
	return rendered
end

--- Build one log line.
---
--- ```lua
--- log.format("request", context, { status = 200, source = "cache", bytes = 120 })
--- --> "Proxy request completed: method=GET path=/people status=200 source=cache duration_ms=3 bytes=120"
--- ```
---@param event string Event name. It is a key of constants.log.messages, for example request.
---@param context RequestContext The request context. The function uses method, uri, and started.
---@param fields table<string, string|number|nil>|nil Extra values: status, source, bytes, error.
---@param now number The current time, in seconds. The duration is now minus context.started.
---@return string line For example Proxy request completed: method=GET path=/people duration_ms=3.
function log.format(event, context, fields, now)
	fields = fields or {}
	local elapsed_ms = math.floor((now - context.started) * constants.time.milliseconds_per_second)

	local texts = List({ "method=" .. context.method, "path=" .. context.uri })
		:extend(log.render_fields(fields, constants.log.leading_fields))
		:append("duration_ms=" .. elapsed_ms)
		:extend(log.render_fields(fields, constants.log.trailing_fields))

	local message = constants.log.messages[event] or constants.log.fallback_message
	return message .. ": " .. texts:join(" ")
end

--- Build one log line for an event that has no request: a message, then name=value pairs.
---
--- ```lua
--- log.format_note("redis-failed", { operation = "read", error = "timeout" })
--- --> "Proxy Redis cache failed: operation=read error=timeout"
--- ```
---@param event string Event name. It is a key of constants.log.messages.
---@param fields table<string, string|number|nil> Values: operation, error, method, path and sub.
---@return string line
function log.format_note(event, fields)
	local message = constants.log.messages[event] or constants.log.fallback_message
	return message .. ": " .. log.render_fields(fields, constants.log.note_fields):join(" ")
end

--- Write one log line to the nginx error log.
---@param level integer nginx log level, for example ngx.INFO or ngx.WARN.
---@param event string Event name, see log.format.
---@param context RequestContext The request context.
---@param fields table<string, string|number|nil>|nil Extra values, see log.format.
---@return nil
function log.write(level, event, context, fields)
	ngx.log(level --[[@as ngx.log.level]], log.format(event, context, fields, ngx.now()))
end

--- Write one log line for an event that has no request to the nginx error log.
---@param level integer nginx log level, for example ngx.ERR or ngx.WARN.
---@param event string Event name, see log.format_note.
---@param fields table<string, string|number|nil> Values, see log.format_note.
---@return nil
function log.note(level, event, fields)
	ngx.log(level --[[@as ngx.log.level]], log.format_note(event, fields))
end

return log
