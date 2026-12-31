require("nvim-treesitter").install({ "svelte", "html", "css", "javascript", "typescript", "hurl" })

local root = vim.env.DEVENV_ROOT

vim.lsp.config("svelte", {
	cmd = { vim.fs.joinpath(root, "console/ui/node_modules/.bin/svelteserver"), "--stdio" },
})

vim.lsp.enable("svelte")
