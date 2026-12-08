;; Host programs for external language support
(set vim.g.node_host_prog "~/.config/npm/bin/neovim-node-host")

;; Disable unused providers for faster startup
(set vim.g.loaded_python_provider 0)
(set vim.g.loaded_python3_provider 0)

;; Enable Tree-sitter highlighting for Lua
(set vim.g.ts_highlight_lua true)

(local opt vim.opt)

;; General settings
(set opt.termguicolors true)
(set opt.mouse :a)
(set opt.updatetime 300)
(set opt.ttimeoutlen 50)
(set opt.timeoutlen 500)
(set opt.inccommand :split)
(set opt.signcolumn :yes)
(set opt.shada ["'10" :<0 :s10 :h])
(set opt.swapfile false)
(opt.formatoptions:remove :o)
(set opt.wrap true)
(set opt.linebreak true)
(set opt.more false)
(set opt.foldmethod :manual)
(set opt.scrolloff 10)
(set opt.number true)
(set opt.list true)
(set opt.ignorecase true)
(set opt.smartcase true)
(set opt.infercase true)
(set opt.showmatch true)
(set opt.autowrite true)
(set opt.shiftround true)
(set opt.expandtab true)
(set opt.undofile true)
(set opt.undodir (.. (vim.fn.stdpath :data) :/undo)) ;; Persistent undo directory
(set opt.secure true)
(set opt.exrc true)
(set opt.splitbelow true)
(set opt.splitright true)

;; Default border for all floating windows (LSP hover, diagnostics, etc.)
(set opt.winborder :rounded)

;; List characters and indentation
(set vim.o.listchars "tab:»·,trail:·,nbsp:·")
(set opt.shiftwidth 2)
(set opt.softtabstop 2)
(set opt.tabstop 2)
(set opt.showtabline 2)

;; Enhanced navigation and formatting
(set vim.o.whichwrap (.. vim.o.whichwrap ",<,>,h,l,[,]"))
(set vim.o.shortmess (.. vim.o.shortmess :cI))
(set vim.o.diffopt (.. vim.o.diffopt ",vertical"))
(set vim.o.tags (.. vim.o.tags ".tags,./tags,tags;"))
(set opt.clipboard :unnamedplus)
(set vim.o.wildignore "*/log/*,*/.git/*,**/*.pyc")

;; Disable unnecessary features
(vim.cmd "set nowb")
(vim.cmd "set nofoldenable")
(vim.cmd "set noshowmode")

;; Experimental redesigned message/cmdline UI (no "Press ENTER" prompts,
;; cmdline highlighting, :messages pager). See :h ui2
(let [(ok ui2) (pcall require :vim._core.ui2)]
  (when ok
    (ui2.enable {})))

;; Use ripgrep if available
(when (> (vim.fn.executable :rg) 0)
  (set vim.opt.grepprg "rg --vimgrep --no-heading")
  (set vim.opt.grepformat "%f:%l:%c:%m,%f:%l:%m"))

(vim.api.nvim_create_autocmd [:BufNewFile :BufRead]
                             {:pattern "*.tsx,*.jsx"
                              :callback #(set vim.opt_local.filetype
                                              :typescriptreact)})

(vim.api.nvim_create_autocmd [:BufNewFile :BufRead]
                             {:pattern :.eslintrc
                              :callback #(set vim.opt_local.filetype :json)})

;; Auto-create parent directories when saving (replaces vim-mkdir/vim-easydir)
(vim.api.nvim_create_autocmd :BufWritePre
                             {:callback (fn [event]
                                          (when (not (event.match:match "^%w%w+:[\\/][\\/]"))
                                            (let [file (or (vim.uv.fs_realpath event.match)
                                                           event.match)]
                                              (vim.fn.mkdir (vim.fn.fnamemodify file
                                                                                ":p:h")
                                                            :p))))})
