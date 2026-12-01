-- Turn the nginx request into a request context and a cache key.

local List = require("pl.List") --[[@as pl.ListClass]]
local cjson = require("cjson.safe")
local constants = require("proxy.constants")
local parser = require("proxy.parser.main")
local regex = require("proxy.regex")
local schemas = require("proxy.schemas.main")
local stringx = require("pl.stringx") --[[@as pl.stringx]]
local sync = require("proxy.sync")
local tablex = require("pl.tablex") --[[@as Tablex]]
local utils = require("proxy.utils")

--- Functions that build the request context and the cache key.
---@class Request
local request = {}

--- Normalize forwarded headers before routing and cache-key construction.
---@param headers RawHeaderMap
---@return HeaderMap|nil normalized nil for ambiguous singleton headers.
function request.normalize_headers(headers)
	---@type HeaderMap
	local normalized = {}
	for _, name in ipairs(constants.headers.forwarded) do
		local value = headers[name] or headers[name:lower()]

		if type(value) == "string" then
			normalized[name] = value
		elseif value then
			if name == "Accept" or name == "Prefer" then
				normalized[name] = table.concat(value, ", ")
			elseif #value == 1 then
				normalized[name] = value[1]
			else
				return nil
			end
		end
	end
	return normalized
end

--- Decode the claims of a bearer token, without checking the signature. PostgREST checks the token.
--- The proxy uses the claims only to keep the cache entries of different users apart.
---@param header string|nil Value of the Authorization header.
---@return JwtClaims|nil claims nil if the header is not a bearer token or the payload is not valid.
local function decode_jwt_claims(header)
	if not header or not stringx.startswith(header, "Bearer ") then return nil end

	local payload = header:match(regex.bearer_payload)
	if not payload then return nil end

	local decoded = utils.decode_base64url(payload)
	local payload_claims = decoded and cjson.decode(decoded)
	if not payload_claims then return nil end
	return (schemas.jwt_claims:validate(payload_claims))
end

--- Change an Accept header to one media type. Equivalent requests then use the same cache key.
--- Only the first media range is used. The function removes quality values and parameters.
---
--- ```lua
--- request.normalize_accept("application/json")                    --> "application/json"
--- request.normalize_accept("Application/JSON; charset=utf-8")     --> "application/json"
--- request.normalize_accept("text/csv, application/json;q=0.9")    --> "text/csv"
--- request.normalize_accept("*/*")                                 --> "application/json"
--- request.normalize_accept(nil)                                   --> "application/json"
--- ```
---@param value string|nil Value of the Accept header.
---@return string media_type
function request.normalize_accept(value)
	if not value or value == "" then return constants.http.default_media_type end

	local first_range = value:match(regex.media_range) or ""
	local media_type = stringx.strip(first_range:lower())
	if media_type == "" or media_type == "*/*" then return constants.http.default_media_type end
	return media_type
end

--- Tell whether PostgREST can stop after the first rows that the table function returns.
--- It cannot for a HEAD, a count, a range, or a media type of PostgREST (a single object, a plan),
--- because each of them needs every row or checks the number of rows.
---@param input {method: string, headers_in: HeaderMap}
---@return boolean
local function can_limit(input)
	local headers = input.headers_in
	return input.method == "GET"
		and headers.Range == nil
		and not (headers.Prefer or ""):find("count=", 1, true)
		and not (headers.Accept or ""):find("vnd.pgrst", 1, true)
end

--- Read the query of a read into the document of the filter header.
---@param input {method: string, args: string|nil, headers_in: HeaderMap}
---@return FilterDocument|nil filter nil for a write, or if there is nothing to push.
function request.read_filter(input)
	if not constants.http.read_methods[input.method] then return nil end

	return parser.parse(input.args or "", { limit = can_limit(input) })
end

--- Ask PostgREST for the exact count where the client asked for a planned or an estimated one.
--- PostgREST reads its guess from the plan, and the plan of a table function always says 1000 rows.
---
--- ```lua
--- request.exact_count("tx=commit, count=estimated") --> "tx=commit, count=exact"
--- ```
---@param prefer string|nil The `Prefer` header.
---@return string|nil prefer The header with every planned or estimated count replaced.
local function exact_count(prefer)
	if prefer == nil then return nil end
	local exact = constants.count.exact
	return (prefer:gsub("count=planned", exact):gsub("count=estimated", exact))
end

--- Make the request headers to send to PostgREST: the allowlisted ones, and the filter header for a read.
--- The function returns a new table and does not change the input.
---@param input {method: string, args: string|nil, headers_in: HeaderMap}
---@param filter FilterDocument|nil The document of the filter header. The function reads the query if it is nil.
---@return HeaderMap headers Headers for the PostgREST request.
function request.make_headers(input, filter)
	filter = filter or request.read_filter(input)
	local filter_json = filter and cjson.encode(filter) or nil

	local names = List(tablex.copy(constants.headers.forwarded))
	if filter_json then names:append(constants.headers.filter) end
	return tablex.pairmap(function(_, name)
		if name == constants.headers.filter then return filter_json, name end

		if name == "Prefer" and constants.http.read_methods[input.method] then
			return exact_count(input.headers_in.Prefer), name
		end

		return input.headers_in[name], name
	end, names)
end

--- Make the name of the table in a path, if the path is a plain table.
---@param uri string Request path.
---@return string|nil name nil if the path is not a plain table name.
local function whole_table_name(uri)
	local table_name = uri:match(regex.table_path)
	if table_name == nil or uri ~= "/" .. table_name or not table_name:match(regex.column_name) then return nil end

	return table_name
end

--- Make the call of the aggregate function: one function of the schema for every table, and the table in the query.
---@param uri string Request path.
---@return string|nil path The path of the function, nil if the path is not a plain table name.
---@return string|nil args The query string of the call, with the name of the table.
local function aggregate_function_call(uri)
	local name = whole_table_name(uri)
	if name == nil then return nil end
	return constants.aggregate.path, constants.aggregate.table_argument .. "=" .. name
end

--- Find the call of the function that runs the aggregate of the request in DuckDB.
--- The function exists only for a plain read of a table as JSON. Any other request goes to the table.
---
--- ```lua
--- request.aggregate_call({ uri = "/people", headers_in = {} }, { aggregate = { items = { ... } } })
--- --> "/rpc/agg", "table=people"
--- request.aggregate_call({ uri = "/people", headers_in = {} }, { columns = { "id" } }) --> nil
--- ```
---@param input NgxRequest
---@param filter FilterDocument|nil The document of the filter header.
---@return string|nil path nil if the request has no aggregate function.
---@return string|nil args The query string of the call.
function request.aggregate_call(input, filter)
	if filter == nil or filter.aggregate == nil or not can_limit(input) then return nil end
	if request.normalize_accept(input.headers_in.Accept) ~= constants.http.default_media_type then return nil end

	return aggregate_function_call(input.uri)
end

--- Read the count mode of a preference that holds only a count: `count=exact`, `count=planned` or `count=estimated`.
---
--- ```lua
--- request.count_preference(" count=planned ") --> "count=planned"
--- request.count_preference("count=exact, return=minimal") --> nil
--- ```
---@param prefer string|nil The `Prefer` header.
---@return string|nil mode nil if the header holds anything else than one of the count modes.
function request.count_preference(prefer)
	local value = stringx.strip(prefer or "")
	if List(constants.count.prefers):contains(value) then return value end
	return nil
end

--- The conditions of a read that the proxy answers with a count in DuckDB. All of them must hold.
---@type (fun(input: NgxRequest): boolean)[]
local count_rules = {
	function(input) return input.method == "GET" end,
	function(input) return input.headers_in.Range == nil end,
	function(input) return request.count_preference(input.headers_in.Prefer) ~= nil end,
	function(input) return not (input.headers_in.Accept or ""):find("vnd.pgrst", 1, true) end,
	function(input) return request.normalize_accept(input.headers_in.Accept) == constants.http.default_media_type end,
}

--- Read the page of a count: the filter of the query with the limit. The page needs a limit and no aggregate.
---@param input NgxRequest
---@return FilterDocument|nil page nil if the proxy cannot push a limit.
local function count_page(input)
	local page = parser.parse(input.args or "", { limit = true })
	if page == nil or page.limit == nil or page.aggregate ~= nil then return nil end
	return page
end

--- Plan the answer of a read with `Prefer: count=exact`, `count=planned` or `count=estimated`: a count in DuckDB and a page that the proxy pins to the
--- snapshot of the count, so PostgREST does not read every row to count it.
--- The plan exists only for a plain GET of a table as JSON, with a `limit`, no `Range`, and no other preference.
---
--- ```lua
--- request.count_plan({ method = "GET", uri = "/people", args = "limit=20", headers_in = { Prefer = "count=exact" } })
--- --> { path = "/rpc/agg", args = "table=people", count_headers = { ... }, page_headers = { ... } }
--- ```
---@param input NgxRequest
---@return CountPlan|nil plan nil if the request keeps the path of PostgREST.
function request.count_plan(input)
	if tablex.find_if(count_rules, function(rule) return not rule(input) end) ~= nil then return nil end

	local path, args = aggregate_function_call(input.uri)
	local page = count_page(input)
	local applied = request.count_preference(input.headers_in.Prefer)
	if path == nil or args == nil or page == nil or applied == nil then return nil end

	local page_headers = request.make_headers(input, page)
	page_headers.Prefer = nil
	local count = { where = page.where, aggregate = { items = { constants.count.item } } }
	---@type HeaderMap
	local count_headers = tablex.copy(page_headers)
	count_headers[constants.headers.filter] = assert(cjson.encode(count))
	return {
		path = path,
		args = args,
		count_headers = count_headers,
		page_headers = page_headers,
		applied = applied,
	}
end

--- Tell whether a request asks for an internal profile, which only the cluster may use.
---@param headers HeaderMap The request headers.
---@return boolean
function request.asks_for_internal_profile(headers)
	local internal = constants.internal_profiles
	return internal[headers["Accept-Profile"] or ""] == true or internal[headers["Content-Profile"] or ""] == true
end

--- Split a path into the name of the schema of the database and the path of PostgREST.
---@param uri string Request path.
---@return string|nil profile `project__schema`, or nil if the path doesn't start with a usable project and schema.
---@return string|nil path The rest of the path, `/` if nothing follows the schema.
local function split_path(uri)
	local project, schema, rest = uri:match(regex.project_path)
	if project == nil or constants.reserved_projects[project] then return nil end
	if rest ~= "" and rest:sub(1, 1) ~= "/" then return nil end

	return project .. constants.schema_separator .. schema, rest == "" and "/" or rest
end

--- Read the project and the schema from the start of a path, and give the profile and the path of PostgREST.
--- The path is `/project/schema/table`. The profile is the name of the schema of the database, `project__schema`.
--- A project that the services of the host reserve, a schema that the configuration doesn't list, and a path with
--- fewer than two segments give nil.
---
--- ```lua
--- request.route("/sales/orders/people", { sales__orders = true })  --> { profile = "sales__orders", path = "/people" }
--- request.route("/sales/orders", { sales__orders = true })         --> { profile = "sales__orders", path = "/" }
--- request.route("/console/orders/people", { console__orders = true }) --> nil
--- request.route("/sales/other/people", { sales__orders = true })   --> nil
--- ```
---@param uri string Request path.
---@param known table<string, boolean>|nil The schemas of the configuration, by physical name.
---@return {profile: string, path: string}|nil route nil if the path names no known schema.
function request.route(uri, known)
	local profile, path = split_path(uri)
	if profile == nil or known == nil or not known[profile] then return nil end

	return { profile = profile, path = path }
end

--- Join a claim that is a text or a list of texts, with commas.
---@param claim string|string[]|nil
---@return string
local function join_claim(claim)
	if type(claim) ~= "table" then return claim or "" end

	return List(claim):join(",")
end

--- Get the identity from the Authorization header: the user, the schemas, the projects, and the role.
--- The role decides what PostgREST answers, and so do the schemas and the projects, because the database expands a
--- project into its schemas. Two tokens that differ only in one of them get different keys.
--- The anonymous identity is used if the header is not a valid token.
---
--- ```lua
--- request.jwt_identity("Bearer h.eyJzdWIiOiJhbGljZSJ9.s")
---   --> { sub = "alice", schemas = "", projects = "", role = "" }
--- request.jwt_identity(nil)
---   --> { sub = "anon", schemas = "", projects = "", role = "" }
--- ```
---@param header string|nil Value of the Authorization header.
---@return JwtIdentity identity The anonymous identity if there is no valid token.
function request.jwt_identity(header)
	local claims = decode_jwt_claims(header)
	if not claims then return { sub = constants.jwt.anonymous_sub, schemas = "", projects = "", role = "" } end

	local sub = claims.preferred_username or claims.sub or constants.jwt.anonymous_sub
	return {
		sub = sub,
		schemas = join_claim(claims.schemas),
		projects = join_claim(claims.projects),
		role = claims.role or "",
	}
end

--- Name the user in the cache key: by its scope, or by its own name if it has no scope.
---@param parts CacheKeyParts
---@return string
local function subject_part(parts)
	if parts.scope then return "scope:" .. parts.scope end

	return "sub:" .. parts.sub
end

--- Write a counter of the key as text, 0 if it is missing.
---@param value integer|nil
---@return string
local function counter(value) return tostring(value or 0) end

--- List the values that decide the answer, in the order of the cache key.
--- Subjects with the same scope have the same grants, so they share the entries. A subject without a scope has its own.
--- The order of the values is part of the key format. Do not change the order.
---@param parts CacheKeyParts
---@return string[] identity
function request.cache_identity(parts)
	return {
		parts.method,
		parts.uri,
		parts.args,
		subject_part(parts),
		parts.schemas,
		parts.projects,
		parts.profile,
		parts.headers.Range or "",
		parts.headers.Prefer or "",
		request.normalize_accept(parts.headers.Accept or ""),
		parts.headers["X-DuckLake-Snapshot"] or "",
		counter(parts.generation),
		parts.role or "",
		counter(parts.revision),
		counter(parts.data_generation),
	}
end

--- Make the cache key: the SHA-256 digest, in hex, of the identity of the request.
--- Two requests have the same key only if all the values in request.cache_identity are equal.
---
--- ```lua
--- request.cache_key(parts)  --> "<64 lowercase hex characters>"
--- ```
---@param parts CacheKeyParts
---@return string key 64 hexadecimal characters.
function request.cache_key(parts)
	local payload, encode_error = cjson.encode(request.cache_identity(parts))
	if payload == nil then error(encode_error) end

	return utils.sha256_hex(payload)
end

--- Find the scope of a user in the configuration.
---@param config SyncConfig
---@param sub string
---@return string|nil
local function find_scope(config, sub)
	if config.scopes == nil then return nil end

	return config.scopes[sub]
end

--- Make the request context from the nginx request.
--- If the table has its own cache_ttl, the proxy uses it. Otherwise it uses the default of config.cache_ttl.
---@param input NgxRequest The request from nginx.
---@param deps RequestDeps The configuration and the current time. The function reads nothing else.
---@return RequestContext context
function request.make_context(input, deps)
	local identity = request.jwt_identity(input.headers_in.Authorization)
	local filter = request.read_filter(input)
	local aggregate_path, aggregate_args = request.aggregate_call(input, filter)

	local table_settings = sync.table_for(deps.config, input.uri)
	local ttl_seconds = (table_settings and table_settings.cache_ttl) or input.cache_ttl or ""

	return {
		method = input.method,
		uri = input.uri,
		args = input.args or "",
		sub = identity.sub,
		scope = find_scope(deps.config, identity.sub),
		schemas = identity.schemas,
		projects = identity.projects,
		role = identity.role,
		profile = input.headers_in["Accept-Profile"] or "",
		generation = input.generation,
		data_generation = input.data_generation,
		revision = deps.config.revision,
		headers = request.make_headers(input, filter),
		aggregate_path = aggregate_path,
		aggregate_args = aggregate_args,
		count = request.count_plan(input),
		postgrest = input.postgrest,
		cache_ttl = tostring(ttl_seconds),
		max_body = tonumber(input.max_body) or 0,
		body = input.body or "",
		disabled_endpoints = deps.config.disabled_endpoints,
		started = deps.now,
	}
end

return request
