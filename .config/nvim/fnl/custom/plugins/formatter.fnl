{1 :stevearc/conform.nvim
 :cmd [:ConformInfo]
 :keys [{1 :<leader>fm
         2 (fn []
             ((. (require :conform) :format) {:async true
                                              :lsp_format :fallback}))
         :desc "Format buffer"}]
 :opts {:formatters_by_ft {:fennel [:fnlfmt]
                           :javascript [:prettier]
                           :javascriptreact [:prettier]
                           :typescript [:prettier]
                           :typescriptreact [:prettier]
                           :html [:prettier]
                           :css [:prettier]
                           :scss [:prettier]
                           :json [:prettier]
                           :jsonc [:prettier]
                           :markdown [:prettier]
                           ;; No formatter listed => `lsp_format :fallback` uses
                           ;; kotlin_lsp, i.e. the IntelliJ/Android Studio
                           ;; formatter with the project's code style.
                           :java (fn []
                                   (if (= (vim.fn.executable :google-java-format)
                                          1)
                                       [:google-java-format]
                                       []))
                           ;; Use the formatter the project itself configures
                           ;; (ktlint or ktfmt), else the IntelliJ formatter.
                           :kotlin (fn [bufnr]
                                     (let [uses? (. (require :custom.kotlin-tools)
                                                    :project-uses?)]
                                       (if (uses? :ktlint bufnr) [:ktlint]
                                           (uses? :ktfmt bufnr) [:ktfmt]
                                           [])))}
        :formatters {:prettier {:command (fn [_ ctx]
                                           (let [matches (vim.fs.find :node_modules/.bin/prettier
                                                                      {:path ctx.dirname
                                                                       :upward true
                                                                       :type :file})]
                                             (or (. matches 1) :prettier)))}
                     :fnlfmt {:command :fnlfmt :args ["-"] :stdin true}
                     :google-java-format {:command :google-java-format
                                          :args ["-"]
                                          :stdin true}}}}
