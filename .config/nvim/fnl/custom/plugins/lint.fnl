{1 :mfussenegger/nvim-lint
 :event [:BufReadPost :BufNewFile]
 :config #(let [lint (require :lint)
                severity {:error vim.diagnostic.severity.ERROR
                          :warning vim.diagnostic.severity.WARN}]
            (local js (require :custom.js-tools))
            (set lint.linters.lit_analyzer
                 {:cmd :node
                  :args [(or vim.g.lit_analyzer_script
                             (.. (vim.fn.stdpath :config)
                                 :/scripts/lit-analyzer.js))
                         (fn []
                           (vim.fn.fnamemodify (assert (vim.uv.fs_realpath (js.bin 0
                                                                                   :lit-analyzer))
                                                       "Could not resolve lit-analyzer")
                                               ":h"))]
                  :stdin false
                  :stream :stdout
                  :ignore_exitcode true
                  :parser (fn [output]
                            (let [diagnostics []]
                              (each [line (output:gmatch "[^\r\n]+")]
                                (let [(lnum col level message) (line:match "^%s*(%d+):(%d+)%s+(%a+)%s+(.+)$")]
                                  (when message
                                    (table.insert diagnostics
                                                  {:lnum (- (tonumber lnum) 1)
                                                   :end_lnum (- (tonumber lnum)
                                                                1)
                                                   :col (tonumber col)
                                                   :end_col (+ (tonumber col) 1)
                                                   :severity (. severity level)
                                                   : message
                                                   :source :lit-analyzer}))))
                              diagnostics))})
            (set lint.linters.oxlint.cmd #(or (js.bin 0 :oxlint) :oxlint))
            (set lint.linters.eslint.cmd #(or (js.bin 0 :eslint) :eslint))
            (vim.api.nvim_create_autocmd [:BufWritePost]
                                         {:pattern [:*.fnl
                                                    :*.js
                                                    :*.jsx
                                                    :*.mjs
                                                    :*.cjs
                                                    :*.mts
                                                    :*.cts
                                                    :*.ts
                                                    :*.tsx
                                                    :*.kt
                                                    :*.kts]
                                          :callback (fn []
                                                      (let [names []]
                                                        (when (= vim.bo.filetype
                                                                 :fennel)
                                                          (table.insert names
                                                                        :fennel))
                                                        ;; ktlint only for projects that use it;
                                                        ;; kotlin_lsp provides the IDE inspections
                                                        (when (and (= vim.bo.filetype
                                                                      :kotlin)
                                                                   (= (vim.fn.executable :ktlint)
                                                                      1)
                                                                   ((. (require :custom.kotlin-tools)
                                                                       :uses-ktlint?)))
                                                          (table.insert names
                                                                        :ktlint))
                                                        (when (vim.tbl_contains [:javascript
                                                                                 :javascriptreact
                                                                                 :typescript
                                                                                 :typescriptreact
                                                                                 :javascript.jsx
                                                                                 :typescript.tsx]
                                                                                vim.bo.filetype)
                                                          (local ox-root
                                                                 (js.oxlint-root 0))
                                                          (if (and ox-root
                                                                   (js.bin 0
                                                                           :oxlint))
                                                              (lint.try_lint :oxlint
                                                                             {:cwd ox-root})
                                                              (vim.diagnostic.reset (lint.get_namespace :oxlint)
                                                                                    0))
                                                          (if (and (not (. (vim.lsp.get_clients {:bufnr 0
                                                                                                 :name :eslint})
                                                                           1))
                                                                   (js.bin 0
                                                                           :eslint)
                                                                   (. (js.project 0)
                                                                      :eslint))
                                                              (table.insert names
                                                                            :eslint)
                                                              (vim.diagnostic.reset (lint.get_namespace :eslint)
                                                                                    0))
                                                          (if (and (js.bin 0
                                                                           :lit-analyzer)
                                                                   (js.lit-source? 0))
                                                              (table.insert names
                                                                            :lit_analyzer)
                                                              (vim.diagnostic.reset (lint.get_namespace :lit_analyzer)
                                                                                    0)))
                                                        (when (> (length names)
                                                                 0)
                                                          (lint.try_lint names))))})
            (set lint.linters_by_ft
                 {:fennel [:fennel]
                  :javascript [:eslint :lit_analyzer]
                  :javascriptreact [:eslint :lit_analyzer]
                  :typescript [:eslint :lit_analyzer]
                  :typescriptreact [:eslint :lit_analyzer]
                  :javascript.jsx [:eslint :lit_analyzer]
                  :typescript.tsx [:eslint :lit_analyzer]}))}
