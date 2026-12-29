(fn project-format [buf]
  [((. (require :custom.js-tools) :formatter) buf)])

{1 :stevearc/conform.nvim
 :cmd [:ConformInfo]
 :keys [{1 :<leader>fm
         2 (fn []
             (local conform (require :conform))
             (local project? (= (. conform.formatters_by_ft vim.bo.filetype)
                                project-format))
             (if (and project? (= 0 (length (conform.list_formatters 0))))
                 (vim.notify (.. "Project formatter unavailable: "
                                 (. (project-format 0) 1))
                             vim.log.levels.WARN)
                 (conform.format {:async true
                                  :lsp_format (if project? :never :fallback)})))
         :desc "Format buffer"}]
 :opts {:formatters_by_ft {:fennel [:fnlfmt]
                           :javascript project-format
                           :javascriptreact project-format
                           :typescript project-format
                           :typescriptreact project-format
                           :html project-format
                           :css project-format
                           :scss project-format
                           :json project-format
                           :jsonc project-format
                           :markdown project-format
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
                                           (or ((. (require :custom.js-tools)
                                                   :bin) ctx.buf :prettier)
                                               :prettier))}
                     :fnlfmt {:command :fnlfmt :args ["-"] :stdin true}
                     :google-java-format {:command :google-java-format
                                          :args ["-"]
                                          :stdin true}}}}
