---@meta

--- The shared counter operations used by the request limiter.
---@class InflightStore
---@field incr fun(self: InflightStore, key: string, delta: integer, init?: integer): number|nil, string|nil
