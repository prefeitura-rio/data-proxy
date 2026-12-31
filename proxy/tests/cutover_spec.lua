local cache = require("proxy.cache")
local helpers = require("tests.helpers")
local request = require("proxy.request")
local sync = require("proxy.sync")

--- Make the context of a request that carries the profile of its schema, as the handler sends it.
---@param input {method?: string, uri: string, args?: string, body?: string}
---@return RequestContext
local function context_of(input)
	local headers_in = { ["Accept-Profile"] = "sales__orders", ["X-Data-Proxy-Schema"] = "forged__schema" }
	return request.make_context(
		helpers.request({
			method = input.method or "GET",
			uri = input.uri,
			args = input.args,
			body = input.body,
			headers_in = headers_in,
		}),
		{ config = sync.empty(), now = 1 }
	)
end

describe("shared serving RPCs", function()
	for _, case in ipairs({
		{ endpoint = "approx_count_distinct", uri = "/rpc/approx_count_distinct" },
		{ endpoint = "changes", uri = "/rpc/changes" },
		{ endpoint = "snapshot", uri = "/rpc/current_snapshot" },
	}) do
		it("sends " .. case.endpoint .. " to " .. case.uri .. " with the authoritative schema", function()
			local context = context_of({
				method = "POST",
				uri = "/rpc/" .. case.endpoint,
				args = "table=orders&start=3",
				body = '{"table":"orders"}',
			})

			assert.equal(case.uri, context.uri)
			assert.equal("table=orders&start=3", context.args)
			assert.equal('{"table":"orders"}', context.body)
			assert.equal("sales__orders", context.profile)
			assert.equal("api", context.headers["Accept-Profile"])
			assert.equal("api", context.headers["Content-Profile"])
			assert.equal("sales__orders", context.headers["X-Data-Proxy-Schema"])
		end)
	end

	it("leaves another RPC on its own path, profile and headers", function()
		local context = context_of({ uri = "/rpc/other" })

		assert.equal("/rpc/other", context.uri)
		assert.equal("sales__orders", context.headers["Accept-Profile"])
		assert.is_nil(context.headers["X-Data-Proxy-Schema"])
	end)
end)

describe("foreign-table request forwarding", function()
	for _, mode in ipairs({ "exact", "planned", "estimated" }) do
		it("forwards the " .. mode .. " count preference and no forged header", function()
			local headers = { Prefer = "count=" .. mode, ["X-DuckLake-Filter"] = "untrusted" }
			local forwarded = request.make_headers({ method = "GET", headers_in = headers })
			assert.same({ Prefer = "count=" .. mode }, forwarded)
		end)
	end

	it("keeps the query string of a read unchanged in the context", function()
		local args = "select=cpf.sum(),payload->>name&cpf=gt.1&order=cpf.desc&limit=5"
		assert.equal(args, context_of({ uri = "/people", args = args }).args)
	end)

	it("retains native count headers in cached responses", function()
		local headers = { ["Content-Range"] = "0-4/1000", ["Preference-Applied"] = "count=planned" }
		assert.same(headers, cache.to_entry(helpers.response({ headers = headers })).headers)
	end)
end)
