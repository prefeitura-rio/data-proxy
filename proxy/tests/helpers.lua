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

--- Encode text as base64url without padding, as a JWT segment is.
---@param text string
---@return string
function helpers.base64url(text) return (ngx.encode_base64(text):gsub("+", "-"):gsub("/", "_"):gsub("=", "")) end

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
		project = "",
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

--- A complete HTTP answer.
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

return helpers
