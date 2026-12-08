local task = import("core.base.task", { anonymous = true })
local project = import("core.project.project", { anonymous = true })
local find_tool = import("lib.detect.find_tool", { anonymous = true })

--- Locate a required Nix tool without downloading packages.
---@param name string
---@return string
local function require_tool(name)
	local found = assert(find_tool(name, { force = true }), "Missing Nix-provided tool: " .. name)

	return found.program
end

--- Collect unique C sources and headers from safe project paths.
---@return string[] sources
---@return string[] headers
local function collect_files()
	local root = os.projectdir()
	local sources, headers = {}, {}

	---@type table<string, boolean>
	local seen = {}

	for _, target in ipairs(project.ordertargets()) do
		for _, file in ipairs(table.join(target:sourcefiles(), (target:headerfiles()))) do
			local absolute = path.absolute(file)
			local relative = path.relative(absolute, root)

			assert(
				relative:startswith("src/") or relative:startswith("tests/"),
				"Source outside src/ or tests/: " .. file
			)

			local current = absolute

			while current ~= root do
				assert(not os.islink(current), "Symlinked source path: " .. file)
				current = path.directory(current)
			end

			assert(os.isfile(file), "Missing source: " .. file)

			if not seen[file] then
				seen[file] = true

				local extension = path.extension(file)

				if extension == ".c" then
					table.insert(sources, file)
				elseif extension == ".h" then
					table.insert(headers, file)
				end
			end
		end
	end

	table.sort(sources)
	table.sort(headers)

	return sources, headers
end

--- Build both targets, check C code, and run the unit tests.
function verify()
	local formatter = require_tool("clang-format")
	local tidy = require_tool("clang-tidy")
	local cppcheck_program = require_tool("cppcheck")

	task.run("config", { yes = true })

	local sources, headers = collect_files()

	assert(not os.islink("compile_commands.json"), "Compilation database must not be a symlink.")

	task.run("build", { all = true, yes = true })
	task.run("project", { kind = "compile_commands", outputdir = ".", lsp = "clangd" })

	os.vrunv(formatter, table.join({ "--dry-run", "--Werror", "--" }, sources, headers))
	os.vrunv(tidy, table.join({ "-p", ".", "--config-file=.clang-tidy" }, sources))

	-- Model Clang's GCC compatibility macros for PostgreSQL atomic headers.
	os.vrunv(cppcheck_program, {
		"--project=compile_commands.json",
		"-D__GNUC__=4",
		"-D__GNUC_MINOR__=2",
		"--enable=warning,performance,portability",
		"--error-exitcode=1",
	})

	task.run("test", { tests = { "unit-tests/*" }, verbose = true, yes = true })
end
