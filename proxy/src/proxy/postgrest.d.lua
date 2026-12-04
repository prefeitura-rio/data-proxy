---@meta

--- An HTTP answer from PostgREST or from the cache.
---@class Response
---@field status integer HTTP status code.
---@field body string Response body.
---@field headers table<string,string> Response headers that are passed on to the client.

--- A function that sends one request to one PostgREST service. It gives the answer or the reason for a failure.
---@alias Sender fun(context: RequestContext, target: string): Response|nil, string|nil

--- A function that waits a number of milliseconds. The default is ngx.sleep.
---@alias Sleeper fun(ms: number)

--- Buffered HTTP requests used by the proxy.
---@class HttpRequest
---@field method string|nil
---@field headers RawHeaderMap|nil
---@field body string|nil
---@field query string|table<string,string>|nil
---@field keepalive boolean|nil

---@class HttpResponse
---@field status integer
---@field body string
---@field headers RawHeaderMap

---@class HttpClient
local Client = {}

---@param milliseconds number
function Client:set_timeout(milliseconds) end

---@param connect number
---@param send number
---@param read number
function Client:set_timeouts(connect, send, read) end

---@param url string
---@param options HttpRequest|nil
---@return HttpResponse|nil response
---@return string|nil reason
function Client:request_uri(url, options) end

---@class HttpModule
---@field new fun(): HttpClient|nil, string|nil
