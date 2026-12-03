-- lua/plugins/mini-ai-safety.lua
local function should_disable_miniai(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local bt = vim.bo[buf].buftype
  local ft = vim.bo[buf].filetype or ""
  return bt ~= "" or ft:match("^snacks_") ~= nil
end

return {
  {
    "nvim-mini/mini.ai",
    init = function()
      local group = vim.api.nvim_create_augroup("dotfiles_miniai_disable", { clear = true })
      vim.api.nvim_create_autocmd({ "BufWinEnter", "BufEnter", "FileType" }, {
        group = group,
        callback = function(event)
          if should_disable_miniai(event.buf) then
            vim.b[event.buf].miniai_disable = true
          end
        end,
      })
    end,
    opts = function(_, opts)
      opts = opts or {}
      opts.silent = true
      return opts
    end,
  },
}
