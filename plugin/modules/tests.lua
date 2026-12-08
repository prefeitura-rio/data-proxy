--- Configure the standalone cmocka test executable.
---@param target Target
function load(target)
	local find_package = import("lib.detect.find_package", { anonymous = true })
	local cmocka = assert(find_package("pkgconfig::cmocka"), "Missing system package cmocka")

	target:add("includedirs", cmocka.includedirs)
	target:add("linkdirs", cmocka.linkdirs)
	target:add("links", cmocka.links)
	target:set("rundir", os.projectdir())
end

--- Reject unit-test builds without C test sources.
function require_sources()
	assert(#os.files("tests/unit/*.c") > 0, "Add cmocka test sources under tests/unit/.")
end
