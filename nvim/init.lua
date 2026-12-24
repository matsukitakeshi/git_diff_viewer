-- git_diff 専用の nvim 設定 (普段の nvim 設定とは完全に独立)
-- NVIM_APPNAME=git_diff で起動されるので、プラグインは ~/.local/share/git_diff に入る

vim.g.mapleader = " "
vim.opt.termguicolors = true
vim.opt.number = true
vim.opt.cursorline = true
vim.opt.signcolumn = "no"
vim.opt.laststatus = 3
vim.opt.showtabline = 0
vim.opt.mouse = "a"
vim.opt.clipboard = "unnamedplus"
vim.opt.ignorecase = true
vim.opt.smartcase = true
vim.opt.scrolloff = 8
vim.opt.wrap = false
vim.opt.swapfile = false
vim.opt.shada = ""
-- 変更のない部分を折りたたまない
vim.opt.foldenable = false
vim.opt.diffopt = { "internal", "filler", "closeoff", "algorithm:histogram", "indent-heuristic", "linematch:60" }
vim.opt.fillchars:append({ diff = "╱" })

local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not (vim.uv or vim.loop).fs_stat(lazypath) then
  vim.fn.system({ "git", "clone", "--filter=blob:none", "--branch=stable", "https://github.com/folke/lazy.nvim.git", lazypath })
end
vim.opt.rtp:prepend(lazypath)

require("lazy").setup({
  {
    "folke/tokyonight.nvim",
    priority = 1000,
    config = function()
      require("tokyonight").setup({ style = "night" })
      vim.cmd.colorscheme("tokyonight")
    end,
  },
  { "nvim-tree/nvim-web-devicons", lazy = true },
  {
    "sindrets/diffview.nvim",
    config = function()
      local close = { "n", "q", "<cmd>qa!<cr>", { desc = "終了" } }
      require("diffview").setup({
        enhanced_diff_hl = true,
        use_icons = vim.env.GIT_DIFF_NO_ICONS == nil,
        file_panel = {
          listing_style = "tree",
          win_config = { width = 45 },
        },
        hooks = {
          diff_buf_win_enter = function(_, winid)
            vim.wo[winid].foldenable = false
            vim.wo[winid].wrap = false
          end,
        },
        keymaps = {
          view = { close },
          file_panel = { close },
          file_history_panel = { close },
        },
      })
    end,
  },
}, {
  install = { colorscheme = { "tokyonight", "habamax" } },
  change_detection = { enabled = false },
  checker = { enabled = false },
  ui = { border = "rounded" },
})

-- ハイライト: tree-sitter のパーサがあれば使い、なければ通常の syntax
vim.cmd("syntax on")
vim.api.nvim_create_autocmd("FileType", {
  callback = function(ev)
    pcall(vim.treesitter.start, ev.buf)
  end,
})


-- Claude への質問パネル (<Leader>a で質問、<Leader>r で差分全体をレビュー)
vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h"))
require("git_diff_ask").setup()
