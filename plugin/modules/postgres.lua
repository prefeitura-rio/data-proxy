--- Locate the saved source fingerprint for a target.
---@param target Target
---@return string
local function fingerprint_path(target)
	return target:dependfile(target:targetfile()) .. ".sources"
end

--- Convert a C source path to its relative bitcode path.
---@param source string
---@return string
local function bitcode_relative_path(source)
	return (source:gsub("%.c$", ".bc"))
end

--- Locate the generated bitcode for a source file.
---@param target Target
---@param source string
---@return string
local function bitcode_path(target, source)
	return path.join(target:autogendir(), "bitcode", bitcode_relative_path(source))
end

--- Configure the PostgreSQL SDK and selected C helpers for a target.
---@param target Target
function load(target)
	local find_tool = import("lib.detect.find_tool", { anonymous = true })
	local cc = assert(os.getenv("CC"), "Enter the Nix environment before running xmake.")
	local compiler = assert(find_tool(cc, { force = true }), "Missing Nix C compiler: " .. cc).program

	for _, kind in ipairs({ "cc", "ld", "sh" }) do
		target:set("toolset." .. kind, compiler)
	end

	--- Read one setting from the selected PostgreSQL installation.
	local function pg_config(option)
		return os.iorunv(os.getenv("PG_CONFIG") or "pg_config", { option }):trim()
	end

	target:add("includedirs", pg_config("--includedir-server"), path.join(pg_config("--includedir"), "internal"))

	for _, option in ipairs({ "--cppflags", "--cflags", "--cflags_sl" }) do
		target:add("cflags", os.argv(pg_config(option)), { force = true })
	end

	local linkflags = os.argv(pg_config("--ldflags"))

	target:add("ldflags", linkflags, { force = true })
	target:add("shflags", linkflags, { force = true })
	target:add("shflags", os.argv(pg_config("--ldflags_sl")), { force = true })

	for _, source in ipairs(table.wrap(target:values("unit_test_helpers"))) do
		assert(os.isfile(source), "Missing " .. source)
		target:add("files", source)
	end
end

-- xmake's timestamp checks miss edits within the same second.
--- Invalidate cached output when source contents change.
---@param target Target
function before_build(target)
	local files = table.join(target:sourcefiles(), (target:headerfiles()))
	table.sort(files)

	local fingerprints = {}

	for _, file in ipairs(files) do
		table.insert(fingerprints, file .. ":" .. assert(hash.sha256(file)))
	end

	local fingerprint = table.concat(fingerprints, "\n")
	local state = fingerprint_path(target)

	if not os.isfile(state) or io.readfile(state) ~= fingerprint then
		target:data_set("rebuilt", true)
	end

	target:data_set("source_fingerprint", fingerprint)
end

-- Save only after a successful build so failed compilation cannot validate stale output.
--- Record the fingerprint for the completed target build.
---@param target Target
function after_build(target)
	local state = fingerprint_path(target)

	os.mkdir(path.directory(state))
	io.writefile(state, target:data("source_fingerprint"))
end

--- Remove the target fingerprint during cleanup.
---@param target Target
function after_clean(target)
	os.rm(fingerprint_path(target))
end

--- Reject builds without the plugin entry-point source.
function require_source()
	assert(os.isfile("src/data_proxy_plugin.c"), "Missing src/data_proxy_plugin.c")
end

--- Compile PostgreSQL LLVM bitcode for the target sources.
---@param target Target
function build_bitcode(target)
	local depend = import("core.project.depend", { anonymous = true })
	local compiler = import("core.tool.compiler", { anonymous = true })

	for _, source in ipairs(target:sourcefiles()) do
		local bitcode = bitcode_path(target, source)
		local flags = compiler.compflags(source, {
			target = target,
			configs = { cflags = { "-O2", "-Wno-ignored-attributes", "-flto=thin", "-emit-llvm" } },
		})

		-- Compile this source when the tracked bitcode inputs change.
		depend.on_changed(function()
			os.mkdir(path.directory(bitcode))

			compiler.compile(source, bitcode, { target = target, compflags = flags })
		end, {
			dependfile = bitcode .. ".d",
			files = table.join(source, (target:headerfiles())),
			values = { flags, target:data("source_fingerprint") },
			changed = not os.isfile(bitcode),
		})
	end
end

--- Install the extension library, SQL files, and LLVM bitcode.
---@param target Target
function install(target)
	local name = target:name()
	local prefix = target:installdir()
	local libdir = path.join(prefix, "lib")

	os.mkdir(libdir)

	os.cp(target:targetfile(), libdir)

	local extensiondir = path.join(prefix, "share", "postgresql", "extension")

	os.mkdir(extensiondir)

	os.cp(name .. ".control", extensiondir)
	os.cp(name .. "--*.sql", extensiondir)

	local bitcodedir = path.join(libdir, "bitcode")
	local arguments = { "-thinlto", "-thinlto-action=thinlink", "-o", name .. ".index.bc" }

	for _, source in ipairs(target:sourcefiles()) do
		local relative = path.join(name, bitcode_relative_path(source))
		local destination = path.join(bitcodedir, relative)

		os.mkdir(path.directory(destination))

		os.cp(bitcode_path(target, source), destination)

		table.insert(arguments, relative)
	end

	os.vrunv("llvm-lto", arguments, { curdir = bitcodedir })
end

--- Remove generated bitcode and the compilation database.
---@param target Target
function clean(target)
	os.rm(path.join(target:autogendir(), "bitcode"))
	os.rm("compile_commands.json")
end
