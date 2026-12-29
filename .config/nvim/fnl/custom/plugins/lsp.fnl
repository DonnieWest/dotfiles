{1 :neovim/nvim-lspconfig
 :event [:BufReadPre :BufNewFile]
 :dependencies [:nvim-lua/plenary.nvim
                :SmiteshP/nvim-navic
                :b0o/schemastore.nvim]
 :config (fn []
           ;; Requiring blink.cmp forces lazy to load it (and its plugin/ file,
           ;; which registers completion capabilities) before servers start.
           (let [_cmp (require :blink.cmp)
                 navic (require :nvim-navic)
                 data-path (vim.fn.stdpath :data)
                 lazy-path (fn [path] (.. data-path :/lazy/ path))
                 ;; Prefer the standalone IntelliJ server; Homebrew's kotlin-lsp
                 ;; cask bundles it beside the legacy launcher.
                 kotlin-lsp-cmd (let [direct (vim.fn.exepath :intellij-server)
                                      launcher (vim.fn.exepath :kotlin-lsp)
                                      real (and (not= launcher "")
                                                (vim.uv.fs_realpath launcher))
                                      bundled (and real
                                                   (.. (vim.fs.dirname real)
                                                       :/bin/intellij-server))]
                                  (if (not= direct "") [direct :--stdio]
                                      (and bundled (vim.uv.fs_stat bundled))
                                      [bundled :--stdio]
                                      [:intellij-server :--stdio]))
                 gradle-ls-bin (lazy-path :vscode-gradle/gradle-language-server/build/install/gradle-language-server/bin/gradle-language-server)
                 gradle-ls-wrapper (.. (vim.fn.stdpath :config)
                                       :/scripts/vscode-gradle-language-server-stdio.js)
                 filter-ts7016-diagnostics (fn [diagnostics]
                                             (vim.tbl_filter (fn [diagnostic]
                                                               (let [code (or diagnostic.code
                                                                              (and diagnostic.user_data
                                                                                   diagnostic.user_data.lsp
                                                                                   diagnostic.user_data.lsp.code))]
                                                                 (not= (tostring code)
                                                                       :7016)))
                                                             (or diagnostics [])))
                 filter-ts7016 (fn [err result ctx config]
                                 (when result
                                   (set result.diagnostics
                                        (filter-ts7016-diagnostics result.diagnostics)))
                                 (vim.lsp.diagnostic.on_publish_diagnostics err
                                                                            result
                                                                            ctx
                                                                            config))
                 js (require :custom.js-tools)
                 servers {:fennel_ls {}
                          ;; Android layouts, manifests, values and drawables
                          :android_xml (require :custom.android-xml)
                          ;; clj-kondo linting, cljfmt formatting, refactorings,
                          ;; and hook/stub configs from deps (e.g. kt-import).
                          ;; Clojure Android apps (android.edn) keep their
                          ;; libraries out of deps.edn: the build tool lists them.
                          :clojure_lsp {:before_init (. (require :custom.android-clojure)
                                                        :lsp-settings)}
                          ;; JetBrains' IntelliJ-based server (`intellij-server` on
                          ;; PATH; installed from github.com/Kotlin/kotlin-lsp
                          ;; releases). Same engine as Android Studio for Kotlin
                          ;; *and* Java: analysis, inspections, formatting, and
                          ;; the JVM debugger used by nvim-dap (see dap.fnl).
                          ;; Root = the Gradle settings dir, not the module dir.
                          :kotlin_lsp {:cmd kotlin-lsp-cmd
                                       :filetypes [:kotlin :java]
                                       :root_markers [[:settings.gradle.kts
                                                       :settings.gradle]
                                                      [:pom.xml
                                                       :build.gradle.kts
                                                       :build.gradle
                                                       :workspace.json]]}
                          ; IMPORTANT: For Android projects, ensure ANDROID_HOME is set
                          ; and the project has been built at least once with './gradlew build'
                          :gradle_ls {:cmd [gradle-ls-wrapper gradle-ls-bin]
                                      :filetypes [:groovy :gradle]
                                      :root_markers [:settings.gradle
                                                     :settings.gradle.kts
                                                     :build.gradle
                                                     :build.gradle.kts]
                                      :init_options {:settings {:gradleWrapperEnabled true}}}
                          :jsonls {:settings {:json {:schemas ((. (require :schemastore)
                                                                  :json :schemas))
                                                     :validate {:enable true}}}}
                          :tsc {:handlers {:textDocument/publishDiagnostics filter-ts7016
                                           :textDocument/diagnostic (fn [err
                                                                         result
                                                                         ctx]
                                                                      (when (and result
                                                                                 result.items)
                                                                        (set result.items
                                                                             (filter-ts7016-diagnostics result.items)))
                                                                      (vim.lsp.diagnostic.on_diagnostic err
                                                                                                        result
                                                                                                        ctx))}
                                :settings {:js/ts {:inlayHints {:parameterNames {:enabled :literals
                                                                                 :suppressWhenArgumentMatchesName true}
                                                                :parameterTypes {:enabled false}
                                                                :variableTypes {:enabled false}
                                                                :propertyDeclarationTypes {:enabled false}
                                                                :functionLikeReturnTypes {:enabled true}
                                                                :enumMemberValues {:enabled false}}}
                                           :typescript {:preferences {:importModuleSpecifier :relative}}}}
                          :custom_elements_ls {:root_dir js.elements-root
                                               :filetypes [:html
                                                           :javascript
                                                           :javascriptreact
                                                           :javascript.jsx
                                                           :typescript
                                                           :typescriptreact
                                                           :typescript.tsx]
                                               :handlers {:textDocument/publishDiagnostics (fn [])}}}
                 on-attach (fn [client bufnr]
                             ;; navic only supports one client per buffer and
                             ;; needs documentSymbol support
                             (when client.server_capabilities.documentSymbolProvider
                               (navic.attach client bufnr)))]
             (set vim.g.navic_silence true)
             (vim.diagnostic.config {:virtual_text false
                                     :virtual_lines {:current_line true}})
             ;; Native LSP progress (replaces fidget.nvim): emit progress
             ;; messages, shown by ui2 and as terminal OSC 9;4 progress bars.
             (vim.api.nvim_create_autocmd :LspProgress
                                          {:group (vim.api.nvim_create_augroup :custom_lsp_progress
                                                                               {})
                                           :callback (fn [ev]
                                                       (let [value ev.data.params.value]
                                                         (when (= (type value)
                                                                  :table)
                                                           (vim.api.nvim_echo [[(or value.message
                                                                                    value.title
                                                                                    :done)]]
                                                                              false
                                                                              {:id (.. :lsp.
                                                                                       ev.data.client_id
                                                                                       "."
                                                                                       (tostring ev.data.params.token))
                                                                               :kind :progress
                                                                               :source :vim.lsp
                                                                               :title value.title
                                                                               :status (if (= value.kind
                                                                                              :end)
                                                                                           :success
                                                                                           :running)
                                                                               :percent value.percentage}))))})
             (vim.api.nvim_create_autocmd :LspAttach
                                          {:callback (fn [args]
                                                       (local bufnr args.buf)
                                                       (local client
                                                              (assert (vim.lsp.get_client_by_id args.data.client_id)
                                                                      "must have valid client"))
                                                       (local map
                                                              (fn [lhs
                                                                   rhs
                                                                   desc]
                                                                (vim.keymap.set :n
                                                                                lhs
                                                                                rhs
                                                                                {:buffer bufnr
                                                                                 : desc})))
                                                       (local toggle-diagnostic-inline
                                                              (fn []
                                                                (let [config (vim.diagnostic.config)
                                                                      enabled (not (or config.virtual_text
                                                                                       config.virtual_lines))]
                                                                  (vim.diagnostic.config {:virtual_text enabled
                                                                                          :virtual_lines enabled}))))
                                                       (local toggle-inlay-hints
                                                              (fn []
                                                                (vim.lsp.inlay_hint.enable (not (vim.lsp.inlay_hint.is_enabled {: bufnr}))
                                                                                           {: bufnr})))
                                                       (map :grr
                                                            #((. (require :telescope.builtin)
                                                                 :lsp_references))
                                                            "LSP references")
                                                       (map :<leader>uv
                                                            toggle-diagnostic-inline
                                                            "Toggle diagnostic inline text")
                                                       (map :<leader>uh
                                                            toggle-inlay-hints
                                                            "Toggle LSP inlay hints")
                                                       (map :<F19>
                                                            vim.lsp.buf.rename
                                                            "LSP rename")
                                                       (map :gd
                                                            #((. (require :telescope.builtin)
                                                                 :lsp_definitions))
                                                            "LSP definitions")
                                                       (map :gD
                                                            vim.lsp.buf.declaration
                                                            "LSP declaration")
                                                       (map "<c-]>"
                                                            vim.lsp.buf.definition
                                                            "LSP definition")
                                                       (vim.lsp.inlay_hint.enable true
                                                                                  {: bufnr})
                                                       (map :<c-k>
                                                            vim.lsp.buf.signature_help
                                                            "LSP signature help")
                                                       (map :gW
                                                            #((. (require :telescope.builtin)
                                                                 :lsp_workspace_symbols))
                                                            "LSP workspace symbols")
                                                       ;; Builtin defaults (no mapping needed):
                                                       ;; K hover, grn rename, gra code action,
                                                       ;; grt type definition, gri implementation,
                                                       ;; grx codelens, gO symbols, i_CTRL-S signature
                                                       (map :g0
                                                            #((. (require :telescope.builtin)
                                                                 :lsp_document_symbols))
                                                            "LSP document symbols")
                                                       ;; Kotlin/Java: organize imports on save
                                                       ;; (disable: vim.g.organize_imports_on_save = false)
                                                       (when (= client.name
                                                                :kotlin_lsp)
                                                         (let [organize #((. (require :custom.kotlin-tools)
                                                                             :organize-imports)
                                                                          bufnr
                                                                          client)]
                                                           (vim.api.nvim_buf_create_user_command bufnr
                                                                                                 :OrganizeImports
                                                                                                 organize
                                                                                                 {:desc "Organize imports (kotlin_lsp)"})
                                                           (vim.api.nvim_create_autocmd :BufWritePre
                                                                                        {:buffer bufnr
                                                                                         :group (vim.api.nvim_create_augroup (.. :custom_organize_imports_
                                                                                                                                 bufnr)
                                                                                                                             {})
                                                                                         :callback #(when (not= vim.g.organize_imports_on_save
                                                                                                                false)
                                                                                                      (organize))})))
                                                       ;; Format Clojure on save with clojure-lsp
                                                       ;; (cljfmt, honouring the project's .cljfmt.edn).
                                                       (when (= client.name
                                                                :clojure_lsp)
                                                         (vim.api.nvim_create_autocmd :BufWritePre
                                                                                      {:buffer bufnr
                                                                                       :group (vim.api.nvim_create_augroup (.. :custom_clojure_lsp_format_
                                                                                                                               bufnr)
                                                                                                                           {})
                                                                                       :callback #(vim.lsp.buf.format {: bufnr
                                                                                                                       :id client.id
                                                                                                                       :timeout_ms 3000})}))
                                                       ;; a truthy return would delete this autocmd
                                                       nil)})
             ;; blink.cmp's plugin/ file already merges its capabilities into
             ;; vim.lsp.config('*'), so no per-server capabilities are needed.
             ;; Global npm: @t1ckbase/vscode-langservers-extracted
             ;; Keep lspconfig's ESLint config detection and FixAll command.
             (local exe (vim.fn.exepath :vscode-eslint-language-server))
             (when (not= exe "")
               (vim.lsp.config :eslint
                               {:cmd [exe :--stdio]
                                :filetypes [:javascript
                                            :typescript
                                            :javascriptreact
                                            :typescriptreact]
                                :settings {:format false}})
               (vim.lsp.enable :eslint))
             (each [server config (pairs servers)]
               (vim.lsp.config server
                               (vim.tbl_extend :force config
                                               {:on_attach on-attach}))
               (vim.lsp.enable server))))}
