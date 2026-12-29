{1 :mfussenegger/nvim-dap
 :keys [:<F5>
        :<F10>
        :<F11>
        :<F12>
        :<leader>dc
        :<leader>dv
        :<leader>di
        :<leader>do
        :<leader>db
        :<leader>dB
        :<leader>dr
        :<leader>dl
        :<leader>dt]
 :dependencies [{1 :igorlfs/nvim-dap-view :opts {:auto_toggle true}}
                :nvim-telescope/telescope-dap.nvim
                {1 :mxsdev/nvim-dap-vscode-js
                 :dependencies [{1 :microsoft/vscode-js-debug
                                 :build "curl -L https://github.com/microsoft/vscode-js-debug/releases/download/v1.117.0/js-debug-dap-v1.117.0.tar.gz -o js-debug-dap.tar.gz && rm -rf out && tar -xzf js-debug-dap.tar.gz && mv js-debug out && rm js-debug-dap.tar.gz"}]}]
 :config (fn []
           (let [dap (require :dap)
                 dap-view (require :dap-view)
                 dap-vscode-js (require :dap-vscode-js)
                 js (require :custom.js-tools)
                 package-root #(js.package-root 0)
                 browser-url #(or vim.b.js_debug_url vim.g.js_debug_url
                                  "http://localhost:5173")
                 nearest-file (fn [name]
                                (let [start (vim.fs.dirname (vim.api.nvim_buf_get_name 0))
                                      matches (vim.fs.find name
                                                           {:path start
                                                            :upward true
                                                            :type :file})]
                                  (. matches 1)))
                 nearest-root (fn [markers]
                                (or (vim.fs.root (vim.api.nvim_buf_get_name 0)
                                                 markers)
                                    (vim.fn.getcwd)))]
             (dap-vscode-js.setup {:debugger_path (.. (vim.fn.stdpath :data)
                                                      :/lazy/vscode-js-debug)
                                   :debugger_cmd [:node
                                                  (.. (vim.fn.stdpath :data)
                                                      :/lazy/vscode-js-debug/out/src/dapDebugServer.js)]
                                   :adapters [:pwa-node
                                              :pwa-chrome
                                              :node-terminal
                                              :pwa-extensionHost]})
             ;; Configurations for JavaScript/TypeScript/Vite
             (set dap.configurations.javascript
                  [{:type :pwa-node
                    :request :launch
                    :name "Launch current file"
                    :program "${file}"
                    :runtimeExecutable #(or vim.b.js_runtime
                                            (and (vim.bo.filetype:match "^typescript")
                                                 (js.bin 0 :tsx))
                                            :node)
                    :cwd package-root
                    :console :integratedTerminal
                    :sourceMaps true
                    :skipFiles [:<node_internals>/** :node_modules/**]}
                   {:type :pwa-node
                    :request :attach
                    :name "Attach to Node process"
                    :processId (fn []
                                 ((. (require :dap.utils) :pick_process)))
                    :cwd package-root
                    :sourceMaps true
                    :skipFiles [:<node_internals>/** :node_modules/**]}
                   {:type :pwa-chrome
                    :request :attach
                    :name "Attach to Chrome"
                    :port 9222
                    :url browser-url
                    :webRoot package-root
                    :sourceMaps true}
                   {:type :pwa-chrome
                    :request :launch
                    :name "Launch Chrome"
                    :url browser-url
                    :webRoot package-root
                    :sourceMaps true}
                   {:type :pwa-node
                    :request :launch
                    :name "Debug Node test file"
                    :runtimeExecutable :node
                    :runtimeArgs [:--test]
                    :program "${file}"
                    :cwd package-root
                    :autoAttachChildProcesses true
                    :sourceMaps true}
                   {:type :pwa-node
                    :request :launch
                    :name "Debug package script"
                    :runtimeExecutable #(. (js.project 0) :manager)
                    :runtimeArgs #[:run (vim.fn.input "Script: ")]
                    :cwd package-root
                    :console :integratedTerminal
                    :autoAttachChildProcesses true
                    :sourceMaps true}
                   {:type :pwa-node
                    :request :launch
                    :name "Debug Vitest current file"
                    :runtimeExecutable :node
                    :runtimeArgs (fn []
                                   [:--inspect-brk
                                    (assert (nearest-file :node_modules/vitest/vitest.mjs)
                                            "Could not find vitest/vitest.mjs")
                                    :run
                                    "${file}"
                                    :--no-file-parallelism])
                    :cwd (fn []
                           (nearest-root [:vitest.config.ts
                                          :vitest.config.js
                                          :vite.config.ts
                                          :vite.config.js]))
                    :console :integratedTerminal
                    :sourceMaps true
                    :skipFiles [:<node_internals>/** :node_modules/**]}])
             ;; TypeScript/React use same configs
             (set dap.configurations.typescript dap.configurations.javascript)
             (set dap.configurations.typescriptreact
                  dap.configurations.javascript)
             (set dap.configurations.javascriptreact
                  dap.configurations.javascript)
             ;; Java, Kotlin, Clojure and Android debugging over JDWP with the
             ;; adapter in scripts/JdwpDap.java: it finds classes by source file,
             ;; so needs no project model. (The debugger inside intellij-server
             ;; refuses to run outside its VS Code extension.)
             (let [project-root (fn []
                                  (nearest-root [:android.edn
                                                 :settings.gradle
                                                 :settings.gradle.kts
                                                 :pom.xml
                                                 :.git]))
                   ask-port (fn []
                              (let [port (vim.fn.input "Port: " :5005)]
                                (or (tonumber port) 5005)))
                   adb (fn [args]
                         (let [out (vim.fn.system (vim.list_extend [:adb] args))]
                           (when (not= vim.v.shell_error 0)
                             (error (.. "adb " (table.concat args " ")
                                        " failed: " out)))
                           (vim.trim out)))
                   forward-app (fn [android serial]
                                 (let [app-id (vim.fn.input "Application id: "
                                                            (or (android.application-id)
                                                                ""))
                                       pid (adb [:-s serial :shell :pidof :-s app-id])]
                                   (assert (not= pid "")
                                           (.. app-id
                                               " is not running (is it a debuggable build?)"))
                                   ;; tcp:0 lets adb pick a free port
                                   (tonumber (adb [:-s serial :forward :tcp:0
                                                   (.. "jdwp:" pid)]))))
                   ;; nvim-dap resumes this coroutine and waits for the port
                   android-port (fn []
                                  (assert (= (vim.fn.executable :adb) 1)
                                          "adb not found; install the Android SDK platform-tools")
                                  (coroutine.create (fn [dap-run]
                                                      (let [android (require :custom.android)]
                                                        (android.with-device (fn [serial]
                                                                               (vim.schedule #(coroutine.resume dap-run
                                                                                                                (forward-app android
                                                                                                                             serial)))))))))]
               (set dap.adapters.jdwp
                    (fn [adapter]
                      ((. (require :custom.java-script) :arguments)
                       (.. (vim.fn.stdpath :config) :/scripts/JdwpDap.java) nil
                       #(adapter {:type :executable
                                  :command :java
                                  :args $
                                  :options {:initialize_timeout_sec 30}}))))
               ;; dap-view errors out, stalling the handshake, on an adapter
               ;; that offers no exception filters
               (tset (. (require :dap-view.state) :exceptions_options) :jdwp [])
               (set dap.configurations.java
                    [{:type :jdwp
                      :request :attach
                      :name "Attach to JVM (port)"
                      :projectRoot project-root
                      :hostName "127.0.0.1"
                      :port ask-port
                      :timeout 30000}
                     {:type :jdwp
                      :request :attach
                      :name "Attach to Android app (adb jdwp)"
                      :projectRoot project-root
                      :hostName "127.0.0.1"
                      :port android-port
                      :timeout 30000}])
               (set dap.configurations.kotlin dap.configurations.java)
               (set dap.configurations.clojure dap.configurations.java))
             ;; Keybindings
             ;; F-keys for debugging
             (vim.keymap.set :n :<F5> dap.continue {:desc "DAP: Continue"})
             (vim.keymap.set :n :<F10> dap.step_over {:desc "DAP: Step Over"})
             (vim.keymap.set :n :<F11> dap.step_into {:desc "DAP: Step Into"})
             (vim.keymap.set :n :<F12> dap.step_out {:desc "DAP: Step Out"})
             ;; Leader-prefixed alternatives
             (vim.keymap.set :n :<leader>dc dap.continue
                             {:desc "DAP: Continue"})
             (vim.keymap.set :n :<leader>dv dap.step_over
                             {:desc "DAP: Step Over"})
             (vim.keymap.set :n :<leader>di dap.step_into
                             {:desc "DAP: Step Into"})
             (vim.keymap.set :n :<leader>do dap.step_out
                             {:desc "DAP: Step Out"})
             ;; Breakpoints
             (vim.keymap.set :n :<leader>db dap.toggle_breakpoint
                             {:desc "DAP: Toggle Breakpoint"})
             (vim.keymap.set :n :<leader>dB
                             (fn []
                               (dap.set_breakpoint (vim.fn.input "Breakpoint condition: ")))
                             {:desc "DAP: Conditional Breakpoint"})
             ;; Other DAP commands
             (vim.keymap.set :n :<leader>dr dap.repl.open
                             {:desc "DAP: Open REPL"})
             (vim.keymap.set :n :<leader>dl dap.run_last
                             {:desc "DAP: Run Last"})
             (vim.keymap.set :n :<leader>dt dap-view.toggle
                             {:desc "DAP: Toggle UI"})))}
