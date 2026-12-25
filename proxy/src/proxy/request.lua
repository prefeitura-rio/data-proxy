-- Turn the nginx request into a request context and a cache key.

local cjson = require("cjson.safe")
local constants = require("proxy.constants")
local regex = require("proxy.regex")
local schemas = require("proxy.schemas.main")
local stringx = require("pl.stringx") --[[@as pl.stringx]]
local sync = require("proxy.sync")
local tablex = require("pl.tablex") --[[@as Tablex]]

local jwt_json = cjson.new()
jwt_json.decode_array_with_array_mt(true)
local utils = require("proxy.utils")

--- Functions that build the request context and the cache key.
---@class Request
local request = {}

local shared_rpcs = {
	["/rpc/approx_count_distinct"] = "/rpc/approx_count_distinct",
	["/rpc/changes"] = "/rpc/changes",
	["/rpc/snapshot"] = "/rpc/current_snapshot",
}

--- Normalize forwarded headers before routing and cache-key construction.
---@param headers RawHeaderMap
---@return HeaderMap|nil normalized nil for rejected or ambiguous headers.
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
	local payload_claims = decoded and jwt_json.decode(decoded)
	if type(payload_claims) ~= "table" or getmetatable(payload_claims.schemas) ~= jwt_json.array_mt then return nil end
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

--- Copy allowlisted request headers without interpreting PostgREST syntax.
---@param input {method: string, uri: string|nil, args: string|nil, headers_in: HeaderMap}
---@return HeaderMap headers
function request.make_headers(input)
	local headers = tablex.pairmap(
		function(_, name) return input.headers_in[name], name end,
		constants.headers.forwarded
	)
	if shared_rpcs[input.uri or ""] then
		headers["X-Data-Proxy-Schema"] = input.headers_in["Accept-Profile"]
		headers["Accept-Profile"] = "api"
		headers["Content-Profile"] = "api"
	end
	return headers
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

--- Get the identity from the Authorization header: the user, the schemas, the project, and the role.
--- Project and schema claims scope the role. The database authorizes requests, and each project gets separate cache keys.
--- The anonymous identity is used if the header is not a valid token.
---
--- ```lua
--- request.jwt_identity("Bearer h.eyJzdWIiOiJhbGljZSJ9.s")
---   --> { sub = "alice", schemas = "", project = "", role = "" }
--- request.jwt_identity(nil)
---   --> { sub = "anon", schemas = "", project = "", role = "" }
--- ```
---@param header string|nil Value of the Authorization header.
---@return JwtIdentity identity The anonymous identity if there is no valid token.
function request.jwt_identity(header)
	local claims = decode_jwt_claims(header)
	if not claims then return { sub = constants.jwt.anonymous_sub, schemas = "", project = "", role = "" } end

	local sub = claims.preferred_username or claims.sub or constants.jwt.anonymous_sub
	return {
		sub = sub,
		schemas = table.concat(claims.schemas, ","),
		project = claims.project,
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
		parts.project,
		parts.profile,
		parts.headers.Range or "",
		parts.headers.Prefer or "",
		request.normalize_accept(parts.headers.Accept or ""),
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

	local table_settings = sync.table_for(deps.config, input.headers_in["Accept-Profile"] or "", input.uri)
	local ttl_seconds = (table_settings and table_settings.cache_ttl) or input.cache_ttl or ""

	return {
		method = input.method,
		uri = shared_rpcs[input.uri] or input.uri,
		args = input.args or "",
		sub = identity.sub,
		scope = find_scope(deps.config, identity.sub),
		schemas = identity.schemas,
		project = identity.project,
		role = identity.role,
		profile = input.headers_in["Accept-Profile"] or "",
		generation = input.generation,
		data_generation = input.data_generation,
		revision = deps.config.revision,
		headers = request.make_headers(input),
		postgrest = input.postgrest,
		cache_ttl = tostring(ttl_seconds),
		max_body = tonumber(input.max_body) or 0,
		body = input.body or "",
		disabled_endpoints = deps.config.disabled_endpoints,
		started = deps.now,
	}
end

return request
