---@meta

--- The values that request.make_context needs besides the request: the table settings and the time.
---@class RequestDeps
---@field config SyncConfig The table settings that main.init loaded.
---@field now number The current time, in seconds, with fractions.

--- The values that decide the cache key of a request.
---@class CacheKeyParts
---@field method string HTTP method.
---@field uri string Request path.
---@field args string Raw query string, empty if absent.
---@field sub string User name taken from the JWT, or anon.
---@field scope string|nil The digest of the grants of the user. nil if the configuration does not list the user.
---@field schemas string Comma-separated schemas claim of the JWT. Empty if absent.
---@field project string Project claim of the JWT. Empty for an anonymous identity.
---@field role string Role claim of the JWT. Empty if absent.
---@field profile string Value of the Accept-Profile header. Empty if absent.
---@field generation integer Policy generation. A change of the access policy gives every cached answer a new key.
---@field data_generation integer Data generation of the schema. A sync run of the schema gives its answers a new key.
---@field revision integer|nil Revision of the access policy and the rules. A change gives every answer a new key.
---@field headers HeaderMap Request headers that are forwarded to PostgREST.

--- A request with all the values that the proxy needs. It does not depend on nginx.
---@class RequestContext: CacheKeyParts
---@field postgrest string Base URL of the PostgREST service.
---@field cache_ttl string Cache lifetime in seconds. Empty if the request must not be cached.
---@field max_body number Largest cacheable body in bytes. 0 means no limit.
---@field body string Request body. Empty if absent.
---@field disabled_endpoints string[] Path prefixes that are never cached.
---@field started number Time at which the proxy started the request (seconds, with fractions).

--- The claims of a JWT that the proxy reads. Other claims are ignored.
---@class JwtClaims
---@field sub string|nil Subject of the token.
---@field preferred_username string|nil User name. It is used before sub.
---@field schemas string[] Short schema names inside the project.
---@field project string The project of the token.
---@field role string|nil The role of the user, one role of rbac.toml.

--- The user, the schemas, the project, and the role from a JWT.
---@class JwtIdentity
---@field sub string User name. The value is preferred_username, or sub, or anon.
---@field schemas string The schemas claim, separated by commas. Empty if the token has no schemas.
---@field project string The single project claim. Empty for an anonymous identity.
---@field role string The role claim. Empty if the token has none.

--- The schema of the payload of a bearer token.
---@class SchemasModule
---@field jwt_claims Schema<JwtClaims>
