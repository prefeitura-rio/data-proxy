local assert = require("luassert")
local cjson = require("cjson.safe")
local tablex = require("pl.tablex") --[[@as Tablex]]

---@class SpecCase<T>
---@field name string
---@field expected T|nil
---@field not_expected T|nil
---@field value T|nil
---@field valid boolean|nil
---@field reason string|nil

--- The helpers that the specs share.
---@class SpecHelpers
---@field NULL table The expected value of a case whose call gives nil.
local helpers = {}

helpers.NULL = {}

local FIXED_NOW = 1000
local LOG_LEVELS = { ERR = 4, WARN = 5, INFO = 7 }

--- Escape the two characters that decode_base64url maps, so a payload survives the round trip.
---@param text string
---@return string
function helpers.encode_url(text) return (text:gsub("_", "%%5F"):gsub("-", "%%2D")) end

--- Fill the ngx names that the proxy modules need, because the unit specs run without nginx.
--- utils.percent_decode calls ngx.unescape_uri, utils.encode_path calls ngx.escape_uri, and
--- utils.decode_base64url calls ngx.decode_base64. The decode keeps the text, so a payload round
--- trips, and gives nil for a "!", so a spec can test that path.
local function install_ngx_stubs()
	ngx = ngx or {}
	---@type table<string, any>
	local stubs = {
		null = {},
		now = function() return FIXED_NOW end,
		log = function() end,
		sleep = function() end,
		unescape_uri = function(value)
			return (value:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
		end,
		escape_uri = function(value)
			return (value:gsub("([^%w%-%._~/])", function(char) return string.format("%%%02X", string.byte(char)) end))
		end,
		decode_base64 = function(text)
			if text:find("!", 1, true) then return nil end
			return (text:gsub("%%5F", "_"):gsub("%%2D", "-"))
		end,
	}

	tablex.foreach(LOG_LEVELS, function(level, name) stubs[name] = level end)

	for name, stub in pairs(stubs) do
		if rawget(ngx, name) == nil then rawset(ngx, name, stub) end
	end
end

--- The comparison of one case, by the field that the case uses to select it.
local comparisons = {
	--- The value equals expected. The value NULL means that the call gives nil.
	---@generic T
	---@param case SpecCase<T>
	---@param call fun(case: SpecCase<T>): T, string?
	expected = function(case, call)
		local expected = case.expected
		if expected == helpers.NULL or expected == cjson.null or expected == ngx.null then expected = nil end
		assert.same(expected, call(case))
	end,
	--- The value does not equal not_expected.
	---@generic T
	---@param case SpecCase<T>
	---@param call fun(case: SpecCase<T>): T, string?
	not_expected = function(case, call) assert.is_not.same(case.not_expected, call(case)) end,
	--- The value equals case.value, the input of the call.
	---@generic T
	---@param case SpecCase<T>
	---@param call fun(case: SpecCase<T>): T, string?
	valid = function(case, call) assert.same(case.value, call(case)) end,
	--- The call gives nil and a reason that matches the pattern.
	---@generic T
	---@param case {reason: string}
	---@param call fun(case: {reason: string}): nil, string
	reason = function(case, call)
		local value, reason = call(case)
		assert.is_nil(value)
		assert.matches(case.reason, reason)
	end,
}

--- The fields that select a comparison. A case without one of them uses expected.
local shapes = { "reason", "valid", "not_expected" }

--- The comparison that a case selects.
---@param case table
---@return function
local function select_comparison(case)
	assert(
		case.expected ~= nil or case.reason ~= nil or case.valid == true or case.not_expected ~= nil,
		"case needs expected, valid, not_expected, or reason: " .. case.name
	)

	local shape = "expected"

	tablex.foreach(shapes, function(field)
		if case[field] ~= nil then shape = field end
	end)

	return comparisons[shape]
end

--- Make the check of one spec file from the busted functions of that file.
--- A case uses one of the `comparisons` fields to say how to compare the value of the call.
---@param describe function
---@param it function
---@return fun(name: string, call: function, cases: table[])
function helpers.check(describe, it)
	return function(name, call, cases)
		describe(name, function()
			tablex.foreachi(cases, function(case)
				local comparison = select_comparison(case)
				it(case.name, function() comparison(case, call) end)
			end)
		end)
	end
end

--- Load the cases of a fixture file.
---@param path string
---@return table[]
function helpers.load_filter_cases(path)
	local file, failure = io.open(path, "r")
	if not file then error(failure) end
	local content = file:read("*a")
	if type(content) ~= "string" then
		file:close()
		error("Cannot read " .. path)
	end
	file:close()
	---@type table[]
	local cases = assert(cjson.decode(content))
	return cases
end

--- A complete context for the request-path specs.
---@param changes table|nil
---@return RequestContext
function helpers.context(changes)
	---@type RequestContext
	local context = {
		method = "GET",
		uri = "/people",
		args = "",
		sub = "anon",
		schemas = "",
		projects = "",
		role = "",
		profile = "",
		generation = 0,
		data_generation = 0,
		headers = {},
		postgrest = "http://postgrest",
		cache_ttl = "60",
		max_body = 0,
		body = "",
		disabled_endpoints = {},
		started = 0,
	}
	tablex.update(context, changes or {})
	return context
end

--- A complete HTTP answer for sender fixtures.
---@param changes table|nil
---@return Response
function helpers.response(changes)
	---@type Response
	local response = { status = 200, body = "", headers = {} }
	tablex.update(response, changes or {})
	return response
end

--- A complete nginx boundary for request and response specs.
---@param changes table|nil
---@return NgxRequest
function helpers.request(changes)
	---@type NgxRequest
	local request = {
		method = "GET",
		uri = "/people",
		headers_in = {},
		headers_out = {},
		generation = 0,
		data_generation = 0,
		postgrest = "http://postgrest",
		respond = function() end,
	}
	tablex.update(request, changes or {})
	return request
end

install_ngx_stubs()

package.preload["resty.sha256"] = function()
	return {
		new = function()
			return {
				update = function() end,
				final = function() return string.rep("x", 32) end,
			}
		end,
	}
end

package.preload["resty.string"] = function()
	return {
		---@param value string
		---@return string
		to_hex = function(value)
			local hex = value:gsub(".", function(char) return string.format("%02x", string.byte(char)) end)
			return hex
		end,
	}
end

package.preload["resty.http"] = function()
	return { new = function() return {} end }
end

package.preload["resty.redis"] = function()
	return { new = function() return {} end }
end

package.preload["resty.lock"] = function()
	return { new = function() return {} end }
end

return helpers
