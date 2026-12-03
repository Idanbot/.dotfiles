local function locked_lazy_commit()
  local fallback = "85c7ff3711b730b4030d03144f6db6375044ae82"
  local ok, lines = pcall(vim.fn.readfile, vim.fn.stdpath("config") .. "/lazy-lock.json")
  if not ok then
    return fallback
  end
  local decoded_ok, lock = pcall(vim.json.decode, table.concat(lines, "\n"))
  if decoded_ok and type(lock) == "table" and type(lock["lazy.nvim"]) == "table" then
    local commit = lock["lazy.nvim"].commit
    if type(commit) == "string" and commit:match("^[0-9a-f]+$") then
      return commit
    end
  end
  return fallback
end

local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not (vim.uv or vim.loop).fs_stat(lazypath) then
  local lazyrepo = "https://github.com/folke/lazy.nvim.git"
  local commit = locked_lazy_commit()
  local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "--no-checkout", lazyrepo, lazypath })
  if vim.v.shell_error == 0 then
    local co = vim.fn.system({ "git", "-C", lazypath, "checkout", "--detach", commit })
    out = out .. co
  end
  if vim.v.shell_error ~= 0 then
    vim.fn.delete(lazypath, "rf")
    vim.api.nvim_echo({
      { "Failed to install lazy.nvim:\n", "ErrorMsg" },
      { out, "WarningMsg" },
    }, true, {})
    if #vim.api.nvim_list_uis() > 0 then
      vim.api.nvim_echo({ { "\nPress any key to exit..." } }, true, {})
      vim.fn.getchar()
    end
    os.exit(1)
  end
end
vim.opt.rtp:prepend(lazypath)

require("lazy").setup({
  spec = {
    -- add LazyVim and import its plugins
    { "LazyVim/LazyVim", import = "lazyvim.plugins" },
    -- import/override with your plugins
    { import = "plugins" },
  },
  defaults = {
    -- By default, only LazyVim plugins will be lazy-loaded. Your custom plugins will load during startup.
    -- If you know what you're doing, you can set this to `true` to have all your custom plugins lazy-loaded by default.
    lazy = false,
    -- It's recommended to leave version=false for now, since a lot the plugin that support versioning,
    -- have outdated releases, which may break your Neovim install.
    version = false, -- always use the latest git commit
    -- version = "*", -- try installing the latest stable version for plugins that support semver
  },
  install = { colorscheme = { "tokyonight", "habamax" } },
  checker = {
    enabled = false, -- keep plugin versions pinned to lazy-lock.json
    notify = false,
  },
  performance = {
    rtp = {
      -- disable some rtp plugins
      disabled_plugins = {
        "gzip",
        -- "matchit",
        -- "matchparen",
        -- "netrwPlugin",
        "tarPlugin",
        "tohtml",
        "tutor",
        "zipPlugin",
      },
    },
  },
})
