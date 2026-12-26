---@meta resty.redis

--- The Redis cache store: it reads and writes cached answers, with one connection for each call.
---@class Redis: pl.Instance
---@field config Config The config that gives the nodes, the password and the database.

--- The Redis client operations used by the proxy.
---@class RedisConnection
local Connection = {}

---@param milliseconds integer
function Connection:set_timeout(milliseconds) end

---@param host string
---@param port integer
---@return integer|nil connected
---@return string|nil reason
function Connection:connect(host, port) end

---@return integer|nil times
---@return string|nil reason
function Connection:get_reused_times() end

---@param password string
---@return string|nil reply
---@return string|nil reason
function Connection:auth(password) end

---@param database integer
---@return string|nil reply
---@return string|nil reason
function Connection:select(database) end

---@param key string
---@return string|userdata|nil value
---@return string|nil reason
function Connection:get(key) end

---@param ... string
---@return (string|userdata)[]|nil values
---@return string|nil reason
function Connection:mget(...) end

---@param key string
---@param ttl string|number
---@param value string
---@return string|boolean|nil reply
---@return string|nil reason
function Connection:setex(key, ttl, value) end

---@param timeout integer
---@param pool_size integer
---@return integer|nil success
---@return string|nil reason
function Connection:set_keepalive(timeout, pool_size) end

---@class RedisModule
---@field new fun(self: RedisModule): RedisConnection|nil, string|nil
local redis = {}

return redis
