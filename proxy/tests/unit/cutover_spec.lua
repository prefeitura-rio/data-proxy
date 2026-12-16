local cache = require("proxy.cache")
local helpers = require("tests.unit.helpers")
local postgrest = require("proxy.postgrest")
local request = require("proxy.request")

describe("shared serving RPCs", function()
	for _, endpoint in ipairs({ "approx_count_distinct", "changes", "snapshot" }) do
		it("routes " .. endpoint .. " with authoritative schema context", function()
			local forwarded = request.make_headers({
				method = "GET",
				uri = "/rpc/" .. endpoint,
				headers_in = { ["Accept-Profile"] = "sales__orders", ["X-Data-Proxy-Schema"] = "forged__schema" },
			})
			assert.equal("api", forwarded["Accept-Profile"])
			assert.equal("api", forwarded["Content-Profile"])
			assert.equal("sales__orders", forwarded["X-Data-Proxy-Schema"])
		end)
	end
end)

describe("foreign-table request forwarding", function()
	for _, mode in ipairs({ "exact", "planned", "estimated" }) do
		it("preserves " .. mode .. " counts and query syntax", function()
			local args = "select=cpf.sum(),payload->>name&cpf=gt.1&order=cpf.desc&limit=5"
			local headers = { Prefer = "count=" .. mode, ["X-DuckLake-Filter"] = "untrusted" }
			local forwarded = request.make_headers({ method = "GET", args = args, headers_in = headers })
			assert.same({ Prefer = "count=" .. mode }, forwarded)
			local context = helpers.context({ uri = "/people", args = args, headers = forwarded })
			local calls = 0
			local answer = helpers.response({
				headers = { ["Content-Range"] = "0-4/1000", ["Preference-Applied"] = "count=" .. mode },
			})
			local result = postgrest.query(context, function(sent)
				calls = calls + 1
				assert.equal("/people", sent.uri)
				assert.equal(args, sent.args)
				return answer
			end)
			assert.equal(1, calls)
			assert.same(answer, result)
		end)
	end

	it("retains native count headers in cached responses", function()
		local headers = { ["Content-Range"] = "0-4/1000", ["Preference-Applied"] = "count=planned" }
		assert.same(headers, cache.to_entry(helpers.response({ headers = headers })).headers)
	end)
end)
