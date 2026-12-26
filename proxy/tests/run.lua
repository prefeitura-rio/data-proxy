-- Run the Busted specs inside OpenResty, so that every spec uses the real ngx API and the real resty libraries.
-- Usage: resty --shdict '<name> <size>' tests/run.lua [busted arguments]

local options = { "--helper=tests.helpers", "--lpath=?.lua;?/init.lua" }

for _, value in ipairs(arg) do
	options[#options + 1] = value
end

if #arg == 0 then options[#options + 1] = "tests" end

for index = #arg, 1, -1 do
	arg[index] = nil
end

for index, value in ipairs(options) do
	arg[index] = value
end

require("busted.runner")({ standalone = false })
