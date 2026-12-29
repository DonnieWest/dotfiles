;; Neotest - Testing framework integration
;; Provides inline test running with virtual text results
{1 :nvim-neotest/neotest
 :keys [:<leader>tn
        :<leader>tf
        :<leader>td
        :<leader>ts
        :<leader>to
        :<leader>tO
        :<leader>tl
        :<leader>tw
        :<leader>tx]
 :dependencies [:nvim-neotest/neotest-jest
                :marilari88/neotest-vitest
                :nvim-neotest/nvim-nio
                :nvim-lua/plenary.nvim
                :nvim-treesitter/nvim-treesitter]
 :config (fn []
           (let [neotest (require :neotest)]
             ;; Kotlin/Java (JVM + Android): discovery via kotlin_lsp, runs
             ;; via Gradle; see fnl/custom/neotest-intellij.fnl
             (neotest.setup {:adapters [(require :neotest-jest)
                                        (require :neotest-vitest)
                                        (require :custom.neotest-intellij)]
                             :icons {:passed "✓"
                                     :running "●"
                                     :failed "✗"
                                     :skipped "○"
                                     :unknown "?"}
                             :floating {:border :rounded
                                        :max_height 0.6
                                        :max_width 0.6}})
             (let [map (fn [lhs rhs desc]
                         (vim.keymap.set :n lhs rhs {: desc}))]
               (map :<leader>tn #(neotest.run.run) "Test nearest")
               (map :<leader>tf #(neotest.run.run (vim.fn.expand "%"))
                    "Test file")
               (map :<leader>td #(neotest.run.run {:strategy :dap})
                    "Debug nearest test")
               (map :<leader>ts #(neotest.summary.toggle) "Toggle test summary")
               (map :<leader>to #(neotest.output.open {:enter true})
                    "Open test output")
               (map :<leader>tO #(neotest.output_panel.toggle)
                    "Toggle test output panel")
               (map :<leader>tl #(neotest.run.run_last) "Repeat last test")
               (map :<leader>tw #(neotest.watch.toggle) "Watch nearest test")
               (map :<leader>tx #(neotest.run.stop) "Stop test"))))}
