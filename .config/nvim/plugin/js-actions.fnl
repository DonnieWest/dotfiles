(local js (require :custom.js-tools))
(vim.api.nvim_create_user_command :JsInfo js.info
                                  {:desc "Show JS/TS tools for this package"})

(fn attach [ev]
  (fn map [key desc action]
    (vim.keymap.set :n (.. :<leader>j key) action {:buffer ev.buf : desc}))

  (fn source [key kind desc]
    (map key desc #(vim.lsp.buf.code_action {:context {:only [kind]
                                                       :diagnostics []}
                                             :apply true})))

  (source :o :source.organizeImports.ts "Organize imports")
  (source :s :source.sortImports.ts "Sort imports")
  (source :u :source.removeUnusedImports.ts "Remove unused imports")
  (source :f :source.fixAll.ts "Fix TypeScript diagnostics")
  (map :a "Quick fixes (including imports)"
       #(vim.lsp.buf.code_action {:context {:only [:quickfix]}}))
  (map :e "ESLint fix all"
       #(if (= 2 (vim.fn.exists ":LspEslintFixAll"))
            (vim.cmd.LspEslintFixAll)
            (vim.notify "ESLint not attached")))
  (map :i "Show JS/TS tools" js.info)
  (map :t "Open nearest TS/JS config"
       #(let [path (. (vim.fs.find [:tsconfig.json :jsconfig.json]
                                   {:upward true
                                    :path (vim.fs.dirname (vim.api.nvim_buf_get_name ev.buf))})
                      1)]
          (if path (vim.cmd.edit (vim.fn.fnameescape path))
              (vim.notify "No TS/JS config found")))))

(vim.api.nvim_create_autocmd :FileType
                             {:pattern [:javascript
                                        :typescript
                                        :javascriptreact
                                        :typescriptreact]
                              :callback attach})
