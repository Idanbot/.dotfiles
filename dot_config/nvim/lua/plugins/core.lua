return {
  {
    "LazyVim/LazyVim",
    opts = {
      colorscheme = "tokyonight",
    },
  },

  {
    "folke/tokyonight.nvim",
    lazy = false,
    priority = 1000,
    opts = {
      style = "night", -- "storm" | "moon" | "night" | "day"
      transparent = true, -- built-in transparency
      styles = {
        sidebars = "transparent",
        floats = "transparent",
      },
    },
  },

  {
    "szymonwilczek/vim-be-better",
    cmd = "VimBeBetter",
  },
}
