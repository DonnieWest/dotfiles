;; Android / Kotlin project tooling, built on the canonical tools:
;; - the Gradle wrapper (build, Android Lint, unit tests) run through overseer,
;;   with compiler errors in the quickfix list
;; - Google's Android CLI (`android`, ships in SDK cmdline-tools): run/install
;;   on a device, emulators, and headless Compose @Preview rendering
;; - optional `adc` hot-reload commands, when that tool is installed
;; Language features, formatting and debugging come from kotlin_lsp
;; (JetBrains' IntelliJ server); see plugins/lsp.fnl and plugins/dap.fnl.

(local M {})
(local kotlin-tools (require :custom.kotlin-tools))

(fn notify [msg ?level]
  (vim.notify msg (or ?level vim.log.levels.INFO) {:title :Android}))

;;; Project discovery ------------------------------------------------------------

(fn current-path []
  (let [path (vim.api.nvim_buf_get_name 0)]
    (if (or (= path "") (path:match "^%a+://")) (vim.fn.getcwd) path)))

(fn gradle-root [?path]
  (vim.fs.root (or ?path (current-path))
               [:settings.gradle.kts :settings.gradle :gradlew]))

(fn module-dir [?path]
  (let [path (or ?path (current-path))
        root (gradle-root path)
        module (vim.fs.root path [:build.gradle.kts :build.gradle])]
    (if (and module root (vim.startswith module root)) module root)))

(fn project []
  (let [root (gradle-root)]
    (if root
        {: root :module (module-dir)}
        (notify "Not in a Gradle project" vim.log.levels.WARN))))

;; Gradle task prefix for a module dir: <root>/feature/home -> ":feature:home"
(fn task-prefix [root module]
  (if (or (= module nil) (= module root))
      ""
      (.. ":" (pick-values 1 (: (module:sub (+ (length root) 2)) :gsub "/" ":")))))

(fn gradlew [root]
  (let [wrapper (.. root :/gradlew)]
    (if (= (vim.fn.executable wrapper) 1) wrapper :gradle)))

(fn capitalize [s]
  (pick-values 1 (s:gsub "^%l" string.upper)))

(fn variant-arg [opts]
  (if (and opts (not= opts.args "")) opts.args :debug))

;;; Task runner (overseer) -------------------------------------------------------

;; Kotlin 2.x ("e: file:///path:l:c msg"), Kotlin 1.x ("e: /path: (l, c): msg"),
;; javac and AAPT errors.
(local errorformat (table.concat ["%t: file://%f:%l:%c %m"
                                  "%t: %f: (%l\\, %c): %m"
                                  "%f:%l: %trror: %m"
                                  "%f:%l: %tarning: %m"
                                  "%tRROR: %f:%l: %m"]
                                 ","))

(fn run-task [name cmd cwd ?opts]
  (let [opts (or ?opts {})
        overseer (require :overseer)
        components [{1 :on_output_quickfix
                     : errorformat
                     :items_only true
                     :open_on_exit :failure
                     :set_diagnostics true
                     :tail false}
                    :default]]
    (when opts.open-on-failure
      (table.insert components
                    {1 :open_output :on_start :never :on_complete :failure}))
    ;; Plain (non-terminal) output buffer: terminal buffers wrap long lines,
    ;; which breaks errorformat matching on long file paths.
    (let [task (overseer.new_task {: name
                                   : cmd
                                   : cwd
                                   :env opts.env
                                   : components
                                   :strategy {1 :jobstart :use_terminal false}})]
      (when opts.on-complete
        (task:subscribe :on_complete
                        (fn [_task status]
                          (opts.on-complete status)
                          nil)))
      (task:start)
      task)))

(fn gradle [args ?opts]
  (let [p (project)]
    (when p
      ;; overseer runs tasks in a terminal; plain console keeps the output
      ;; free of progress escape codes so the errorformat can parse it
      (run-task (.. "gradle " (table.concat args " "))
                (vim.list_extend [(gradlew p.root) :--console=plain] args)
                p.root ?opts))))

(fn module-task [task ?opts]
  (let [p (project)]
    (when p
      (gradle [(.. (task-prefix p.root p.module) ":" task)] ?opts))))

(fn android-cli? []
  (or (= (vim.fn.executable :android) 1)
      (notify "Android CLI (`android`) not found; it ships with the SDK cmdline-tools"
              vim.log.levels.ERROR)))

(fn android-cli [args name]
  (let [p (project)]
    (when (and p (android-cli?))
      (run-task name (vim.list_extend [:android :--no-metrics] args) p.module
                {:open-on-failure true}))))

;;; Build / run / devices ----------------------------------------------------------

(fn build [opts]
  (module-task (.. :assemble (capitalize (variant-arg opts)))))

(fn run-app []
  ;; Builds, installs (delta install) and launches the default activity
  (android-cli [:run] "android run"))

(fn install-app []
  (android-cli [:install] "android install"))

(fn devices []
  (vim.system [:adb :devices :-l] {:text true}
              (vim.schedule_wrap (fn [res]
                                   (notify (vim.trim (.. (or res.stdout "")
                                                         (or res.stderr ""))))))))

;; adb serial (emulator-5554, ...) of the running emulator for an AVD name
(fn emulator-serial [avd]
  (let [out (vim.fn.system [:adb :devices])]
    (accumulate [found nil serial (out:gmatch "(emulator%-%d+)%s+device") &until found]
      (let [name (vim.fn.system [:adb :-s serial :emu :avd :name])]
        (when (= (vim.trim (or (name:match "^([^\r\n]+)") "")) avd)
          serial)))))

;; Window mode: "scrcpy" (default on Wayland when installed) runs the emulator
;; headless and mirrors it in scrcpy, a native Wayland (SDL) window; the
;; emulator's own window can't be: its Qt and GPU renderer are X11-only.
;; "native" uses the emulator window (through XWayland on Wayland sessions).
(fn emulator-window-mode []
  (or vim.g.android_emulator_window
      (if (and vim.env.WAYLAND_DISPLAY (= (vim.fn.executable :scrcpy) 1))
          :scrcpy
          :native)))

(fn mirror [avd]
  (let [serial (emulator-serial avd)]
    (if serial
        ;; Own session + no pipes back to nvim, so the window outlives nvim
        (vim.fn.jobstart [:sh
                          :-c
                          "exec setsid scrcpy -s \"$1\" --window-title \"$2\" </dev/null >/dev/null 2>&1"
                          :sh
                          serial
                          avd]
                         {:detach true})
        (notify (.. "Couldn't find the adb serial of " avd)
                vim.log.levels.ERROR))))

(fn emulator [opts]
  (when (android-cli?)
    (let [name (and opts opts.args)]
      (if (and name (not= name ""))
          (if (= (emulator-window-mode) :scrcpy)
              (if (emulator-serial name)
                  (mirror name) ; already running: just open a window on it
                  (run-task (.. "emulator " name " (headless + scrcpy)")
                            [:android
                             :--no-metrics
                             :emulator
                             :start
                             :--headless
                             name]
                            (vim.fn.getcwd)
                            {:on-complete (fn [status]
                                            (when (= status :SUCCESS)
                                              (mirror name)))}))
              ;; The emulator's bundled Qt has no Wayland plugin, so with a
              ;; Wayland-only QT_QPA_PLATFORM it exits at startup. A fallback
              ;; list such as "wayland-egl;xcb" already works; else XWayland.
              (let [qpa (or vim.env.QT_QPA_PLATFORM "")]
                (run-task (.. "emulator " name)
                          [:android :--no-metrics :emulator :start name]
                          (vim.fn.getcwd)
                          {:env (when (and vim.env.WAYLAND_DISPLAY
                                           vim.env.DISPLAY
                                           (or (= qpa "")
                                               (and (qpa:match "^wayland")
                                                    (not (qpa:find :xcb)))))
                                  {:QT_QPA_PLATFORM :xcb})})))
          (vim.system [:android :--no-metrics :emulator :list] {:text true}
                      (vim.schedule_wrap (fn [res]
                                           (let [names (icollect [line (: (or res.stdout
                                                                              "")
                                                                          :gmatch
                                                                          "[^\n]+")]
                                                         (let [n (vim.trim line)]
                                                           (when (and (not= n "")
                                                                      (not (n:find "%s")))
                                                             n)))]
                                             (if (= (length names) 0)
                                                 (notify "No virtual devices found (create one with `android emulator create`)"
                                                         vim.log.levels.WARN)
                                                 (vim.ui.select names
                                                                {:prompt "Start emulator:"}
                                                                (fn [choice]
                                                                  (when choice
                                                                    (emulator {:args choice})))))))))))))

;;; Android Lint -> quickfix -----------------------------------------------------

(fn xml-decode [s]
  (pick-values 1
               (-> s
                   (: :gsub "&quot;" "\"")
                   (: :gsub "&apos;" "'")
                   (: :gsub "&lt;" "<")
                   (: :gsub "&gt;" ">")
                   (: :gsub "&#xA;" " ")
                   (: :gsub "&amp;" "&"))))

(fn xml-attr [attrs key]
  (let [v (and attrs (attrs:match (.. "%s" key "=\"(.-)\"")))]
    (and v (xml-decode v))))

(fn lint-items [report]
  (let [f (io.open report :r)]
    (when f
      (let [xml (f:read :*a)
            items []]
        (f:close)
        (each [attrs body (xml:gmatch "<issue%s(.-)>(.-)</issue>")]
          (let [severity (xml-attr attrs :severity)
                location (body:match "<location(.-)/>")]
            (table.insert items
                          {:filename (xml-attr location :file)
                           :lnum (tonumber (or (xml-attr location :line) 1))
                           :col (tonumber (or (xml-attr location :column) 1))
                           :type (if (or (= severity :Error)
                                         (= severity :Fatal))
                                     :E
                                     (= severity :Warning)
                                     :W
                                     :I)
                           :text (.. "[" (or (xml-attr attrs :id) "?") "] "
                                     (or (xml-attr attrs :message) ""))})))
        items))))

(fn lint [opts]
  (let [p (project)
        variant (variant-arg opts)]
    (when p
      (module-task (.. :lint (capitalize variant))
                   {:on-complete (fn [_status]
                                   (let [report (.. p.module
                                                    :/build/reports/lint-results-
                                                    variant :.xml)
                                         items (lint-items report)]
                                     (if (not items)
                                         (notify (.. "No lint report at " report)
                                                 vim.log.levels.WARN)
                                         (= (length items) 0)
                                         (notify "Android Lint: no issues")
                                         (do
                                           (vim.fn.setqflist [] " "
                                                             {:title "Android Lint"
                                                              : items})
                                           (vim.cmd "botright copen")
                                           (vim.cmd.wincmd :p)))))}))))

(fn unit-tests [opts]
  (module-task (.. :test (capitalize (variant-arg opts)) :UnitTest)
               {:open-on-failure true}))

;;; Compose previews (android preview render) --------------------------------------

(local preview {:fqn nil
                :name nil
                :module nil
                :results []
                :index 1
                :win nil
                :img nil
                :job nil
                :progress-id nil})

(fn progress [msg status ?title]
  (let [id (vim.api.nvim_echo [[msg]] false
                              {:id preview.progress-id
                               :kind :progress
                               :source :android
                               :title (or ?title :ComposePreview)
                               : status})]
    (set preview.progress-id (if (= status :running) id nil))))

(fn images-supported? []
  (and (not vim.g.android_preview_external) vim.ui.img (not vim.env.TMUX)
       (or vim.env.KITTY_WINDOW_ID (= vim.env.TERM :xterm-kitty)
           (vim.tbl_contains [:ghostty :WezTerm] vim.env.TERM_PROGRAM))))

(fn png-size [path]
  (let [f (io.open path :rb)]
    (when f
      (let [header (f:read 24)]
        (f:close)
        (when (and header (= (header:sub 2 4) :PNG))
          (let [(w1 w2 w3 w4 h1 h2 h3 h4) (header:byte 17 24)]
            [(+ (* w1 16777216) (* w2 65536) (* w3 256) w4)
             (+ (* h1 16777216) (* h2 65536) (* h3 256) h4)]))))))

(fn close-viewer []
  (when preview.img
    (pcall vim.ui.img.del preview.img)
    (set preview.img nil))
  (when (and preview.win (vim.api.nvim_win_is_valid preview.win))
    (vim.api.nvim_win_close preview.win true))
  (set preview.win nil))

(var show-viewer nil)

(fn cycle [delta]
  (let [n (length preview.results)]
    (when (> n 0)
      (set preview.index (+ 1 (% (+ (- preview.index 1) delta) n)))
      (show-viewer))))

(set show-viewer
     (fn []
       (close-viewer)
       (let [result (. preview.results preview.index)
             path (and result result.imagePath)]
         (if (not (and path (vim.uv.fs_stat path)))
             (notify "Rendered image not found" vim.log.levels.ERROR)
             (not (images-supported?))
             (vim.ui.open path)
             (let [[pw ph] (or (png-size path) [1 2])
                   aspect (* 2 (/ pw ph)) ; terminal cells are ~2x taller than wide
                   max-w (math.floor (* vim.o.columns 0.5))
                   max-h (- vim.o.lines 6)
                   (w h) (let [w (math.ceil (* max-h aspect))]
                           (if (<= w max-w) (values w max-h)
                               (values max-w
                                       (math.max 1
                                                 (math.ceil (/ max-w aspect))))))
                   row 1
                   col (- vim.o.columns w 3)
                   n (length preview.results)
                   buf (vim.api.nvim_create_buf false true)]
               (vim.api.nvim_buf_set_lines buf 0 -1 false
                                           (fcollect [_ 1 h] ""))
               (set preview.win
                    (vim.api.nvim_open_win buf false
                                           {:relative :editor
                                            : row
                                            : col
                                            :width w
                                            :height h
                                            :style :minimal
                                            :border :rounded
                                            :title (.. " " (or preview.name "")
                                                       (if (> n 1)
                                                           (.. " (" preview.index
                                                               "/" n ")")
                                                           "")
                                                       " ")
                                            :footer " <leader>cpn/cpN cycle · cpo open · cpq close "
                                            :focusable true}))
               (vim.api.nvim_set_option_value :bufhidden :wipe {: buf})
               (set preview.img
                    (vim.ui.img.set (vim.fn.readblob path)
                                    {:row (+ row 2)
                                     :col (+ col 2)
                                     :width w
                                     :height h
                                     :zindex 60}))
               (let [group (vim.api.nvim_create_augroup :ComposePreviewViewer
                                                        {})]
                 (vim.api.nvim_create_autocmd :WinClosed
                                              {: group
                                               :pattern (tostring preview.win)
                                               :once true
                                               :callback (fn []
                                                           (when preview.img
                                                             (pcall vim.ui.img.del
                                                                    preview.img)
                                                             (set preview.img
                                                                  nil)))})
                 (vim.api.nvim_create_autocmd :VimResized
                                              {: group
                                               :callback (fn []
                                                           (when preview.win
                                                             (show-viewer)))}))
               (each [lhs f (pairs {:q close-viewer
                                    :<Esc> close-viewer
                                    :n #(cycle 1)
                                    :p #(cycle -1)
                                    :o #(vim.ui.open path)})]
                 (vim.keymap.set :n lhs f {:buffer buf :nowait true})))))))

(fn preview-dir [module]
  (vim.fs.joinpath (vim.fn.stdpath :cache) :compose-preview
                   (vim.fn.sha256 module)))

(fn decode-cli-json [stdout]
  (let [start (if (= (stdout:sub 1 1) "{") 1
                  (let [i (stdout:find "\n{")] (and i (+ i 1))))]
    (when start
      (let [(ok data) (pcall vim.json.decode (stdout:sub start))]
        (when ok data)))))

(fn cli-error [data res]
  (or (and data data.globalError)
      (and data data.results (. data.results 1)
           (. data.results 1 :error))
      (vim.trim (.. (or res.stderr "") "\n" (or res.stdout "")))))

(var pick-preview nil)

(fn render [fqn module name ?fallback]
  (when (android-cli?)
    (when preview.job
      (pcall #(preview.job:kill 15)))
    (progress (.. "Rendering " name "…") :running)
    (set preview.job
         (vim.system [:android
                      :--no-metrics
                      :preview
                      :render
                      :--format=json
                      :--daemon
                      (.. :--fqn= fqn)
                      :-o
                      (preview-dir module)]
                     {:cwd module :text true}
                     (vim.schedule_wrap (fn [res]
                                          (set preview.job nil)
                                          (let [data (decode-cli-json (or res.stdout
                                                                          ""))
                                                results (icollect [_ r (ipairs (or (and data
                                                                                        data.results)
                                                                                   []))]
                                                          (when r.imagePath r))]
                                            (if (and data data.success
                                                     (> (length results) 0))
                                                (do
                                                  (progress (.. "Rendered " name)
                                                            :success)
                                                  (set preview.fqn fqn)
                                                  (set preview.name name)
                                                  (set preview.module module)
                                                  (set preview.results results)
                                                  (set preview.index 1)
                                                  (show-viewer))
                                                (do
                                                  (progress (.. "Failed to render "
                                                                name)
                                                            :failed)
                                                  (if ?fallback
                                                      (pick-preview module name)
                                                      (notify (.. "Preview render failed:\n"
                                                                  (cli-error data
                                                                             res))
                                                              vim.log.levels.ERROR)))))))))))

;; List the module's previews (optionally those named `?name`) and render one.
(set pick-preview
     (fn [module ?name]
       (when (android-cli?)
         (progress "Listing previews…" :running)
         (vim.system [:android :--no-metrics :preview :list :--format=json]
                     {:cwd module :text true}
                     (vim.schedule_wrap (fn [res]
                                          (let [data (decode-cli-json (or res.stdout
                                                                          ""))
                                                all (or (and data data.previews)
                                                        [])
                                                named (icollect [_ p (ipairs all)]
                                                        (when (and ?name
                                                                   (vim.endswith p.methodFqn
                                                                                 (.. "."
                                                                                     ?name)))
                                                          p))
                                                choices (if (> (length named) 0)
                                                            named
                                                            all)]
                                            (progress "Listed previews" :success)
                                            (if (= (length choices) 0)
                                                (notify (.. "No @Preview functions found\n"
                                                            (cli-error data res))
                                                        vim.log.levels.WARN)
                                                (= (length choices) 1)
                                                (let [fqn (. choices 1 :methodFqn)]
                                                  (render fqn module
                                                          (fqn:match "([^.]+)$")))
                                                (vim.ui.select choices
                                                               {:prompt "Compose preview:"
                                                                :format_item #$.methodFqn}
                                                               (fn [choice]
                                                                 (when choice
                                                                   (render choice.methodFqn
                                                                           module
                                                                           (choice.methodFqn:match "([^.]+)$")))))))))))))

;; Find the @Preview-annotated function at the cursor and build its JVM name.
(fn child-of-type [node kind]
  (accumulate [found nil child _ (node:iter_children) &until found]
    (when (= (child:type) kind) child)))

(fn preview-annotated? [fn-node buf]
  (let [mods (child-of-type fn-node :modifiers)]
    (and mods (accumulate [found false child _ (mods:iter_children) &until found]
                (and (= (child:type) :annotation)
                     (let [name (: (vim.treesitter.get_node_text child buf)
                                   :match "^@([%w_.]+)")]
                       (not= nil (and name (name:find :Preview)))))))))

(fn preview-at-cursor []
  (let [buf (vim.api.nvim_get_current_buf)
        (ok node) (pcall vim.treesitter.get_node {:bufnr buf})]
    (var fn-node (and ok node))
    (while (and fn-node (not= (fn-node:type) :function_declaration))
      (set fn-node (fn-node:parent)))
    (when (and fn-node (preview-annotated? fn-node buf))
      (let [name (vim.treesitter.get_node_text (child-of-type fn-node
                                                              :simple_identifier)
                                               buf)
            containers []
            lines (vim.api.nvim_buf_get_lines buf 0 -1 false)]
        (var parent (fn-node:parent))
        (while parent
          (let [kind (parent:type)]
            (if (or (= kind :class_declaration) (= kind :object_declaration))
                (let [n (child-of-type parent :type_identifier)]
                  (when n
                    (table.insert containers 1
                                  (vim.treesitter.get_node_text n buf))))
                (= kind :companion_object)
                (let [n (child-of-type parent :type_identifier)]
                  (table.insert containers 1
                                (if n (vim.treesitter.get_node_text n buf)
                                    :Companion)))))
          (set parent (parent:parent)))
        (var pkg nil)
        (var jvm-name nil)
        (each [_ line (ipairs lines) &until pkg]
          (set jvm-name
               (or jvm-name (line:match "^%s*@file:JvmName%(%s*\"([%w_$]+)\"")))
          (set pkg (line:match "^%s*package%s+([%w_.]+)")))
        (let [facade (or jvm-name
                         (.. (capitalize (vim.fn.fnamemodify (vim.api.nvim_buf_get_name buf)
                                                             ":t:r"))
                             :Kt))
              parts (if pkg [pkg] [])]
          (if (> (length containers) 0)
              (each [_ c (ipairs containers)] (table.insert parts c))
              (table.insert parts facade))
          (table.insert parts name)
          {:fqn (table.concat parts ".") : name})))))

(fn preview-current []
  (let [p (project)]
    (when p
      (let [target (preview-at-cursor)]
        (if target
            (render target.fqn p.module target.name true)
            (pick-preview p.module))))))

(fn preview-list []
  (let [p (project)]
    (when p (pick-preview p.module))))

(fn preview-refresh-on-save []
  (when (and preview.fqn preview.win (vim.api.nvim_win_is_valid preview.win)
             (= (module-dir) preview.module))
    (render preview.fqn preview.module preview.name)))

(fn preview-release []
  (when (android-cli?)
    (vim.system [:android :--no-metrics :preview :release] {:text true}
                (vim.schedule_wrap #(notify "Preview renderer released")))))

;;; adc hot reload (optional external tool) ----------------------------------------

(fn adc [subcommand]
  (let [p (project)]
    (when p
      (when (vim.uv.fs_stat (.. p.root :/jetstart.config.json))
        (notify "JetStart project detected; prefer 'jetstart dev' for hot reload"
                vim.log.levels.WARN))
      (run-task (.. "adc reload " subcommand) [:adc :reload subcommand] p.root))))

(local adc-state {:auto-apply false})

(fn toggle-auto-apply []
  (set adc-state.auto-apply (not adc-state.auto-apply))
  (let [group (vim.api.nvim_create_augroup :AndroidReload {:clear true})]
    (when adc-state.auto-apply
      (vim.api.nvim_create_autocmd :BufWritePost
                                   {: group
                                    :pattern [:*.kt :*.kts :*.xml]
                                    :callback #(when (gradle-root)
                                                 (adc :apply))})))
  (notify (.. "Android auto-apply on save "
              (if adc-state.auto-apply :enabled :disabled))))

;;; Logcat -------------------------------------------------------------------------

(fn read-file [path]
  (let [f (io.open path :r)]
    (when f
      (let [text (f:read :*a)]
        (f:close)
        text))))

;; applicationId of the current module, else of the first app module
(fn application-id [p]
  (let [from (fn [dir]
               (accumulate [id nil _ name (ipairs [:build.gradle.kts :build.gradle])
                            &until id]
                 (let [text (read-file (.. dir "/" name))]
                   (and text
                        (or (text:match "applicationId%s*=?%s*[\"']([%w%._]+)[\"']")
                            (text:match "namespace%s*=?%s*[\"']([%w%._]+)[\"']"))))))]
    (or (and (let [t (read-file (.. p.module :/build.gradle.kts))]
               (and t (t:find "com.android.application" 1 true)))
             (from p.module))
        (accumulate [id nil _ file (ipairs (vim.fn.glob (.. p.root
                                                            "/*/build.gradle{,.kts}")
                                                        false true))
                     &until id]
          (let [text (read-file file)]
            (and text (text:find "applicationId" 1 true)
                 (from (vim.fs.dirname file)))))
        (from p.module))))

;; Jump from "at com.x.Foo.bar(Foo.kt:42)" (or "Foo.kt:42") to the source
(fn logcat-jump [root]
  (let [line (vim.api.nvim_get_current_line)
        (file lnum) (line:match "([%w_$]+%.[kj][ta][va]?a?):(%d+)")]
    (if (not file)
        (notify "No Foo.kt:NN location on this line" vim.log.levels.WARN)
        (let [matches (vim.tbl_filter #(not ($:find "/build/" 1 true))
                                      (vim.fs.find file
                                                   {:path root
                                                    :type :file
                                                    :limit math.huge}))
              open (fn [path]
                     (vim.cmd.wincmd :p)
                     (vim.cmd.edit (vim.fn.fnameescape path))
                     (pcall vim.api.nvim_win_set_cursor 0 [(tonumber lnum) 0]))]
          (if (= (length matches) 0)
              (notify (.. file " is not in this project (library or framework code)"))
              (= (length matches) 1)
              (open (. matches 1))
              (vim.ui.select matches {:prompt (.. file ":")}
                             (fn [choice] (when choice (open choice)))))))))

(fn logcat [opts]
  (let [p (project)]
    (when p
      (let [pkg (if (and opts (not= opts.args "")) opts.args
                    (application-id p))]
        (if (not pkg)
            (notify "Couldn't find the applicationId; use :AndroidLogcat <package>"
                    vim.log.levels.ERROR)
            (let [cmd (if (= (vim.fn.executable :pidcat) 1)
                          [:pidcat pkg] ; follows the app across restarts
                          [:sh
                           :-c
                           "pid=$(adb shell pidof -s \"$1\" | tr -d '\\r'); if [ -z \"$pid\" ]; then echo \"$1 is not running\"; exit 1; fi; exec adb logcat -v color --pid=\"$pid\""
                           :sh
                           pkg])]
              (vim.cmd "botright 15split")
              (vim.cmd.enew)
              (vim.fn.jobstart cmd {:term true :cwd p.root})
              (pcall vim.api.nvim_buf_set_name 0 (.. "logcat://" pkg))
              (each [_ lhs (ipairs [:gf :<CR>])]
                (vim.keymap.set :n lhs #(logcat-jump p.root)
                                {:buffer true
                                 :desc "Jump to the source of a stack frame"}))
              (vim.cmd.normal :G)))))))

;;; Android docs (official Knowledge Base via `android docs`) ---------------------

(fn open-doc [url title]
  (vim.system [:android :--no-metrics :docs :fetch url] {:text true}
              (vim.schedule_wrap (fn [res]
                                   (let [text (or res.stdout "")
                                         ;; drop the CLI's status lines before the article
                                         body (or (text:match "\n%-%-%-%-+\n(.*)$")
                                                  text)
                                         lines (vim.split (.. "# " title "\n\n<" url ">\n\n"
                                                              body)
                                                          "\n")
                                         name (.. "android-docs://" (url:gsub "^kb://" ""))
                                         existing (vim.fn.bufnr name)]
                                     (if (= (vim.trim body) "")
                                         (notify (.. "Couldn't fetch " url)
                                                 vim.log.levels.ERROR)
                                         (do
                                           (vim.cmd.vsplit)
                                           (if (> existing 0)
                                               (vim.api.nvim_set_current_buf existing)
                                               (let [buf (vim.api.nvim_create_buf true
                                                                                  true)]
                                                 (vim.api.nvim_buf_set_name buf name)
                                                 (vim.api.nvim_buf_set_lines buf 0 -1
                                                                             false lines)
                                                 (vim.api.nvim_set_option_value :filetype
                                                                                :markdown
                                                                                {: buf})
                                                 (vim.api.nvim_set_option_value :modifiable
                                                                                false
                                                                                {: buf})
                                                 (vim.api.nvim_set_current_buf buf))))))))))

(fn search-docs [query]
  (progress (.. "Searching: " query) :running :AndroidDocs)
  (vim.system [:android :--no-metrics :docs :search query] {:text true}
              (vim.schedule_wrap (fn [res]
                                   (let [results []]
                                     (each [title url summary (: (or res.stdout "")
                                                                 :gmatch
                                                                 "%d+%. ([^\n]+)\n%s+URL: (kb://[^\n]+)\n%s+([^\n]*)")]
                                       (table.insert results
                                                     {: title : url : summary}))
                                     (progress (.. "Searched: " query) :success :AndroidDocs)
                                     (if (= (length results) 0)
                                         (notify (.. "No Android docs found for: "
                                                     query)
                                                 vim.log.levels.WARN)
                                         (vim.ui.select results
                                                        {:prompt (.. "Android docs: "
                                                                     query)
                                                         :format_item #(.. $.title
                                                                           "  — "
                                                                           $.summary)}
                                                        (fn [choice]
                                                          (when choice
                                                            (open-doc choice.url
                                                                      choice.title))))))))))

(fn docs [opts]
  (when (android-cli?)
    (let [query (and opts opts.args)]
      (if (and query (not= query ""))
          (search-docs query)
          (vim.ui.input {:prompt "Android docs: "
                         :default (vim.fn.expand :<cword>)}
                        (fn [input]
                          (when (and input (not= (vim.trim input) ""))
                            (search-docs input))))))))

;;; Setup ----------------------------------------------------------------------------

(local gradle-tasks [:assembleDebug
                     :installDebug
                     :lintDebug
                     :testDebugUnitTest
                     :connectedDebugAndroidTest
                     :updateDebugScreenshotTest
                     :validateDebugScreenshotTest
                     :clean
                     :build
                     :dependencies
                     :tasks
                     :--refresh-dependencies
                     :--stacktrace])

(fn M.setup []
  (let [command vim.api.nvim_create_user_command
        map (fn [lhs rhs desc] (vim.keymap.set :n lhs rhs {: desc}))
        completer (fn [words]
                    (fn [lead]
                      (vim.tbl_filter #(vim.startswith $ lead) words)))
        variant-complete (completer [:debug :release])]
    ;; New Kotlin files get their package line from the source-set path
    (let [group (vim.api.nvim_create_augroup :KotlinPackageInsert {})]
      (vim.api.nvim_create_autocmd :BufNewFile
                                   {: group
                                    :pattern :*.kt
                                    :callback (fn [args]
                                                (pcall kotlin-tools.maybe-insert-package
                                                       args.buf))})
      (vim.api.nvim_create_autocmd :BufWritePost
                                   {: group
                                    :pattern :*.kt
                                    :callback preview-refresh-on-save}))
    (command :Gradle #(gradle $.fargs)
             {:nargs "+"
              :complete (completer gradle-tasks)
              :desc "Run ./gradlew in the project root"})
    (command :AndroidBuild build
             {:nargs "?"
              :complete variant-complete
              :desc "Assemble the current module (default: debug)"})
    (command :AndroidRun run-app {:desc "Build, install and launch (android run)"})
    (command :AndroidInstall install-app {:desc "Build and install (android install)"})
    (command :AndroidLint lint
             {:nargs "?"
              :complete variant-complete
              :desc "Android Lint for the current module -> quickfix"})
    (command :AndroidTest unit-tests
             {:nargs "?"
              :complete variant-complete
              :desc "Run the module's local unit tests"})
    (command :AndroidDevices devices {:desc "List connected devices (adb)"})
    (command :AndroidEmulator emulator
             {:nargs "?" :desc "Start an emulator (pick if no name given)"})
    (command :ComposePreview preview-current
             {:desc "Render the @Preview at the cursor"})
    (command :ComposePreviewList preview-list
             {:desc "Pick a @Preview of this module to render"})
    (command :ComposePreviewClose close-viewer {:desc "Close the preview viewer"})
    (command :ComposePreviewNext #(cycle 1) {:desc "Next rendered preview"})
    (command :ComposePreviewPrev #(cycle -1) {:desc "Previous rendered preview"})
    (command :ComposePreviewRelease preview-release
             {:desc "Stop the background preview renderer"})
    (command :AndroidLogcat logcat
             {:nargs "?"
              :desc "App logcat (pidcat/adb); gf/<CR> jumps to stack frames"})
    (map :<leader>Ag logcat "Android: logcat")
    (command :AndroidDocs docs
             {:nargs "*" :desc "Search the official Android docs (Knowledge Base)"})
    (map :<leader>Ad docs "Android: search docs")
    (map :<leader>Ab build "Android: build module")
    (map :<leader>Ar run-app "Android: run app")
    (map :<leader>Al lint "Android: lint")
    (map :<leader>At unit-tests "Android: unit tests")
    (map :<leader>cpp preview-current "Compose: render preview at cursor")
    (map :<leader>cpl preview-list "Compose: pick preview")
    (map :<leader>cpn #(cycle 1) "Compose: next preview image")
    (map :<leader>cpN #(cycle -1) "Compose: previous preview image")
    (map :<leader>cpo
         #(let [r (. preview.results preview.index)]
            (when r (vim.ui.open r.imagePath)))
         "Compose: open preview image externally")
    (map :<leader>cpq close-viewer "Compose: close preview")
    (when (= (vim.fn.executable :adc) 1)
      (command :AndroidReloadInit #(adc :init) {:desc "adc reload init"})
      (command :AndroidReloadApply #(adc :apply) {:desc "adc reload apply"})
      (command :AndroidReloadStatus #(adc :status) {:desc "adc reload status"})
      (command :AndroidReloadClear #(adc :clear) {:desc "adc reload clear"})
      (command :AndroidReloadToggleAuto toggle-auto-apply
               {:desc "Toggle adc apply on save"})
      (map :<leader>alr #(adc :init) "adc: init reload")
      (map :<leader>ala #(adc :apply) "adc: apply changes")
      (map :<leader>als #(adc :status) "adc: status")
      (map :<leader>alc #(adc :clear) "adc: clear session")
      (map :<leader>alt toggle-auto-apply "adc: toggle apply on save"))))

M
