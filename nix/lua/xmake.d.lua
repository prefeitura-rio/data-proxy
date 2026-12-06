---@meta

-- Compatibility declarations for APIs absent from the pinned xmake addon.

---@class Target
---@field add fun(self: Target, key: string, ...: any)
---@field values fun(self: Target, key: string): string[]?
---@field sourcefiles fun(self: Target): string[]
---@field dependfile fun(self: Target, file: string): string
---@field data_set fun(self: Target, key: string, value: any)
---@field data fun(self: Target, key: "source_fingerprint"): string

---@class string
---@field trim fun(self: string): string
---@field startswith fun(self: string, prefix: string): boolean

---@class XmakeCompileOptions
---@field target Target
---@field configs? {cflags: string[]}
---@field compflags? string[]

---@class XmakeCompiler
---@field compflags fun(source: string, options: XmakeCompileOptions): string[]
---@field compile fun(source: string, output: string, options: XmakeCompileOptions)

---@class XmakeDependOptions
---@field dependfile string
---@field files string[]
---@field values table
---@field changed boolean

---@class XmakeDepend
---@field on_changed fun(callback: fun(), options: XmakeDependOptions)

---@class XmakePackage
---@field includedirs string[]
---@field linkdirs string[]
---@field links string[]

---@class XmakeTool
---@field program string

---@alias XmakeFindTool fun(name: string, options?: {force: boolean}): XmakeTool?
---@alias XmakeFindPackage fun(name: string): XmakePackage?

---@class XmakeOption
---@field get fun(name: string): boolean?

---@class XmakeTask
---@field run fun(name: string, options: table)

---@class XmakeProject
---@field ordertargets fun(): Target[]

---@overload fun(name: "core.tool.compiler", options: {anonymous: boolean}): XmakeCompiler
---@overload fun(name: "core.project.depend", options: {anonymous: boolean}): XmakeDepend
---@overload fun(name: "lib.detect.find_package", options: {anonymous: boolean}): XmakeFindPackage
---@overload fun(name: "lib.detect.find_tool", options: {anonymous: boolean}): XmakeFindTool
---@overload fun(name: "core.base.option", options: {anonymous: boolean}): XmakeOption
---@overload fun(name: "core.base.task", options: {anonymous: boolean}): XmakeTask
---@overload fun(name: "core.project.project", options: {anonymous: boolean}): XmakeProject
---@param name ExtensionModuleAlias
---@return ExtensionModule
function import(name) end

---@class XmakePath
---@field join fun(...: string): string
---@field directory fun(value: string): string
---@field absolute fun(value: string): string
---@field relative fun(value: string, root: string): string
---@field extension fun(value: string): string
path = {}

---@class XmakeHash
---@field sha256 fun(file: string): string
hash = {}

---@param value string
---@return string[]
function os.argv(value) end

---@return string
function os.projectdir() end

---@param name string
---@return string|nil
function os.getenv(name) end

---@param file string
---@return boolean
function os.islink(file) end

---@param program string
---@param arguments string[]
---@param options? {curdir: string}
function os.vrunv(program, arguments, options) end

---@param ... string|string[]
---@return string[]
function table.join(...) end

---@overload fun(value: string): string[]
---@param value string[]|nil
---@return string[]
function table.wrap(value) end

---@param file string
---@return string
function io.readfile(file) end

---@param file string
---@param contents string
function io.writefile(file, contents) end
