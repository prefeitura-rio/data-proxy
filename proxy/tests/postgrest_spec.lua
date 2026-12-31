local helpers = require("tests.helpers")
local postgrest = require("proxy.postgrest")

local check = helpers.check(describe, it)

local read =
	helpers.context({ method = "GET", uri = "/people", args = "", started = 0, postgrest = "http://postgrest" })
local write =
	helpers.context({ method = "POST", uri = "/people", args = "", started = 0, postgrest = "http://postgrest" })

check("postgrest.should_retry", function(case) return postgrest.should_retry(case.context, case.response) end, {
	{
		name = "retries a read after a 502",
		context = read,
		response = helpers.response({ status = 502 }),
		expected = true,
	},
	{
		name = "retries a read after a 503",
		context = read,
		response = helpers.response({ status = 503 }),
		expected = true,
	},
	{
		name = "retries a read after a 504",
		context = read,
		response = helpers.response({ status = 504 }),
		expected = true,
	},
	{ name = "retries a read that failed", context = read, response = nil, expected = true },
	{
		name = "retries a HEAD",
		context = { method = "HEAD" },
		response = helpers.response({ status = 503 }),
		expected = true,
	},
	{ name = "does not retry a 200", context = read, response = helpers.response({ status = 200 }), expected = false },
	{ name = "does not retry a 404", context = read, response = helpers.response({ status = 404 }), expected = false },
	{ name = "does not retry a 500", context = read, response = helpers.response({ status = 500 }), expected = false },
	{
		name = "does not retry a write after a 503",
		context = write,
		response = helpers.response({ status = 503 }),
		expected = false,
	},
	{ name = "does not retry a write that failed", context = write, response = nil, expected = false },
})

check("postgrest.forwarded_headers", function(case) return postgrest.forwarded_headers(case.headers) end, {
	{
		name = "unwraps a single upstream header value",
		headers = { ["Content-Type"] = { "application/json" } },
		expected = { ["Content-Type"] = "application/json" },
	},
	{
		name = "preserves multiple authentication challenges",
		headers = { ["WWW-Authenticate"] = { "Bearer", "Basic" } },
		expected = { ["WWW-Authenticate"] = "Bearer, Basic" },
	},
	{
		name = "keeps the allowlisted headers",
		headers = { ["Content-Type"] = "application/json", ["X-Source"] = "ducklake", ["Location"] = "/a" },
		expected = { ["Content-Type"] = "application/json", ["X-Source"] = "ducklake", ["Location"] = "/a" },
	},
	{
		name = "drops a header that is not allowlisted",
		headers = { ["Set-Cookie"] = "a=1", ["X-Source"] = "ducklake" },
		expected = { ["X-Source"] = "ducklake" },
	},
	{
		name = "refuses a repeated Content-Type",
		headers = { ["Content-Type"] = { "application/json", "text/csv" } },
		expected = helpers.NULL,
	},
	{
		name = "refuses a repeated Content-Range",
		headers = { ["Content-Range"] = { "0-1/2", "0-2/3" } },
		expected = helpers.NULL,
	},
	{
		name = "refuses a repeated X-Source",
		headers = { ["X-Source"] = { "ducklake", "bigquery" } },
		expected = helpers.NULL,
	},
	{ name = "gives an empty table for no headers", headers = {}, expected = {} },
	{ name = "gives an empty table if no header is allowlisted", headers = { Server = "x" }, expected = {} },
})
