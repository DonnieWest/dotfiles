;; Android / Kotlin project tooling, built on the canonical tools:
;; - the Gradle wrapper (build, Android Lint, unit tests) run through overseer,
;;   with compiler errors in the quickfix list
;; - Google's Android CLI (`android`, ships in SDK cmdline-tools): run/install
;;   on a device, emulators, and headless Compose @Preview rendering
;; Language features, formatting and debugging come from kotlin_lsp
;; (JetBrains' IntelliJ server); see plugins/lsp.fnl and plugins/dap.fnl.

(local M {})
(local kotlin-tools (require :custom.kotlin-tools))
(local devices-store (require :custom.android-device))
(local clojure-app (require :custom.android-clojure))
(local fallback (require :custom.android-fallback))
(local crash (require :custom.android-crash))
(local resources (require :custom.android-resources))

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

(fn clojure-root []
  (clojure-app.root (current-path)))

;; A Clojure app has no modules: its root is all there is
(fn project []
  (let [root (clojure-root)]
    (if root
        {: root :module root}
        (let [root (gradle-root)]
          (if root
              {: root :module (module-dir)}
              (notify "Not in an Android project" vim.log.levels.WARN))))))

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

(fn read-file [path]
  (let [f (io.open path :r)]
    (when f
      (let [text (f:read :*a)]
        (f:close)
        text))))

(fn build-script [dir]
  (or (read-file (.. dir :/build.gradle.kts))
      (read-file (.. dir :/build.gradle))))

;;; Variants and the application module -----------------------------------------

;; Names declared in `productFlavors { ... }`: create("x"), register("x") or
;; a Groovy `x { ... }` block
(fn flavors [module]
  (let [text (or (build-script module) "")
        block (text:match "productFlavors%s*(%b{})")
        names []]
    (when block
      (let [body (block:sub 2 -2)]
        (each [name (body:gmatch "create%(%s*[\"']([%w_]+)[\"']")]
          (table.insert names name))
        (each [name (body:gmatch "register%(%s*[\"']([%w_]+)[\"']")]
          (table.insert names name))
        (when (= (length names) 0)
          (each [name (: (body:gsub "%b{}" "{}") :gmatch "([%a_][%w_]*)%s*{}")]
            (table.insert names name)))))
    names))

(fn application? [dir]
  (let [text (build-script dir)]
    (and text (not= nil (or (text:find "applicationId" 1 true)
                            (text:find "com.android.application" 1 true)
                            (text:find "android%.application%)"))))))

;; The variant to build, lint and test: the one set with :AndroidVariant, else
;; debug (of the first flavor, if the module has flavors: AGP has no plain
;; lintDebug or testDebugUnitTest then)
(fn default-variant [p]
  (let [saved (devices-store.get p.root :variant)
        flavor (. (flavors p.module) 1)]
    (if (not saved) (if flavor (.. flavor :Debug) :debug)
        ;; a library without the app's flavors has only the build type
        (or flavor (application? p.module)) saved
        (saved:find "Debug$") :debug
        (saved:find "Release$") :release
        saved)))

(fn variant-arg [p opts]
  (if (and opts (not= opts.args "")) opts.args (default-variant p)))

;; The current module if it is an app, else the project's first app module
(fn app-module [p]
  (if (application? p.module) p.module
      (accumulate [found nil _ file (ipairs (let [files []]
                                              (each [_ glob (ipairs ["/*" "/*/*"])]
                                                (vim.list_extend files
                                                                 (vim.fn.glob (.. p.root
                                                                                  glob
                                                                                  "/build.gradle{,.kts}")
                                                                              false
                                                                              true)))
                                              files))
                   &until found]
        (let [dir (vim.fs.dirname file)]
          (when (application? dir) dir)))))

;; AGP's record of what it built for a variant (app id, APKs)
(fn output-metadata [module variant]
  (accumulate [found nil _ file (ipairs (vim.fn.globpath (.. module
                                                             :/build/outputs/apk)
                                                         "**/output-metadata.json"
                                                         false true))
               &until found]
    (let [(ok data) (pcall vim.json.decode (read-file file))]
      (when (and ok (= data.variantName variant))
        (set data.dir (vim.fs.dirname file))
        data))))

;;; Task runner (overseer) -------------------------------------------------------

;; Kotlin 2.x ("e: file:///path:l:c msg", with a colon after the column in
;; Gradle script errors), KSP, Kotlin 1.x ("e: /path: (l, c): msg"), javac and
;; AAPT errors (manifest errors report a line:col-line:col range).
(local errorformat (table.concat [;; the Clojure build tool, clj-kondo and clojure.test
                                  "%trror: %f:%l: %m"
                                  "%f:%l:%c: %t%*[^:]: %m"
                                  "%tAIL in %m (%f:%l)"
                                  "%tRROR in %m (%f:%l)"
                                  "%t: file://%f:%l:%c: %m"
                                  "%t: file://%f:%l:%c %m"
                                  "%t: [ksp] %f:%l: %m"
                                  "%t: %f: (%l\\, %c): %m"
                                  "%\\s%#%tRROR: %f:%l:%c-%*[0-9]:%*[0-9]: %m"
                                  "%\\s%#%tRROR: %f:%l:%c: %m"
                                  "%f:%l: %trror: %m"
                                  "%f:%l: %tarning: %m"
                                  "%tRROR: %f:%l: %m"
                                  "%E%*[^(](Failed to compile resource file: %f: . Cause: %*[^:]: ParseError at [row\\,col]:[%l\\,%c]"
                                  "%Z%*[ ]Message: %m"
                                  ;; failed unit test (file name only)
                                  "%E    %m at %f:%l"]
                                 ","))

;; AAPT names resources "com.example.app-main-5:/layout/x.xml"; AGP records
;; which directory each such prefix stands for.
(fn aapt-source-dirs [root]
  (let [dirs {}]
    (each [_ file (ipairs (vim.fn.globpath root
                                           "**/build/intermediates/*source_set_path_map*/**/file-map.txt"
                                           false true))]
      (each [line (io.lines file)]
        (let [(prefix dir) (line:match "^(%S+) (.+)$")]
          (when prefix (tset dirs prefix dir)))))
    dirs))

;; The directory a prefix stands for; its number can differ from the map's when
;; the build failed before the map was rewritten.
(fn source-dir [dirs prefix]
  (or (. dirs prefix)
      (let [stem (.. "^" (vim.pesc (prefix:gsub "%-%d+$" "")) "%-%d+$")]
        (accumulate [found nil k dir (pairs dirs) &until found]
          (when (k:match stem) dir)))))

;; Errors in merged values files point into AGP's merged copy; its blame log maps
;; merged lines back to source lines (both 0-based).
(fn merged-source [root output lnum]
  (var found nil)
  (var best -1)
  (each [_ file (ipairs (vim.fn.globpath root
                                         "**/build/intermediates/merged_res_blame_folder/**/values.json"
                                         false true))]
    (let [(ok data) (pcall vim.json.decode
                           (table.concat (vim.fn.readfile file) "\n"))]
      (each [_ log (ipairs (or (and ok data.logs) []))]
        (when (= log.outputFile output)
          (each [_ m (ipairs log.map)]
            (when m.source
              (let [from (vim.split m.from.startLines ",")]
                (each [i to (ipairs (vim.split m.to.startLines ","))]
                  (let [to (tonumber to)]
                    (when (and (<= to (- lnum 1)) (> to best))
                      (set best to)
                      (set found
                           {:filename m.source
                            :lnum (+ (tonumber (. from i)) (- lnum to))})))))))))))
  found)

;; Failed tests name only the file.
(fn find-source [root name]
  (. (vim.tbl_filter #(not ($:find "/build/" 1 true))
                     (vim.fs.find name {:path root :type :file :limit math.huge}))
     1))

;; Resolve AAPT paths and test file names, and drop repeats (Gradle prints
;; compiler errors twice).
(fn tidy-quickfix [title root]
  (let [list (vim.fn.getqflist {:title 1 :items 1 :id 0})]
    (when (= list.title title)
      (var dirs nil)
      (let [seen {}
            items []]
        (each [_ item (ipairs list.items)]
          (let [name (if (> item.bufnr 0) (vim.api.nvim_buf_get_name item.bufnr)
                         "")
                (prefix rel) (name:match "([^/]+%-%d+):(/.*)$")]
            (when prefix
              (set dirs (or dirs (aapt-source-dirs root)))
              (let [source (or (merged-source root (.. prefix ":" rel) item.lnum)
                               (let [dir (source-dir dirs prefix)]
                                 (and dir {:filename (.. dir rel)})))]
                (when source
                  (set item.filename source.filename)
                  (set item.lnum (or source.lnum item.lnum))
                  (set item.bufnr nil))))
            (let [base (or (name:match "([%w_$]+%.[kj][ta][va]?a?)$")
                           (name:match "([%w_]+%.cljc?)$"))]
              (when (and base (not (vim.uv.fs_stat name)))
                (let [source (find-source root base)]
                  (when source
                    (set item.filename source)
                    (set item.bufnr nil)))))
            (let [key (table.concat [(or item.filename name) item.lnum
                                     item.col item.text]
                                    "\0")]
              (when (not (. seen key))
                (tset seen key true)
                (table.insert items item)))))
        (vim.fn.setqflist [] :r {:id list.id : items})))))

(fn run-task [name cmd cwd ?opts]
  (let [opts (or ?opts {})
        overseer (require :overseer)
        components [{1 :on_output_quickfix
                     : errorformat
                     :items_only true
                     :open_on_exit (if opts.quiet :never :failure)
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
      (task:subscribe :on_complete
                      (fn [_task status]
                        (tidy-quickfix name cwd)
                        (when opts.on-complete (opts.on-complete status))
                        nil))
      (task:start)
      task)))

(fn gradle [args ?opts]
  (let [p (project)]
    (if (and p (clojure-app.root p.root))
        (notify "A Clojure app has no Gradle build" vim.log.levels.WARN)
        p
      (let [run (fn [?serial]
                  ;; plain console keeps the output free of progress escape
                  ;; codes so the errorformat can parse it
                  (run-task (.. "gradle " (table.concat args " "))
                            (vim.list_extend [(gradlew p.root) :--console=plain]
                                             args)
                            p.root
                            (vim.tbl_extend :force (or ?opts {})
                                            {:env (and ?serial
                                                       {:ANDROID_SERIAL ?serial})})))]
        ;; without ANDROID_SERIAL Gradle installs on every connected device
        (if (accumulate [found false _ arg (ipairs args)]
              (or found
                  (not= nil (: (arg:match "[^:]*$") :match "^u?n?install%u"))
                  (not= nil (arg:find "connected%u"))))
            (devices-store.with-device p.root run)
            (run))))))

(fn module-task [task ?opts]
  (let [p (project)]
    (when p
      (gradle [(.. (task-prefix p.root p.module) ":" task)] ?opts))))

(set M.run-task run-task)

(fn android-cli? []
  (or (= (vim.fn.executable :android) 1)
      (notify "Android CLI (`android`) not found; it ships with the SDK cmdline-tools"
              vim.log.levels.ERROR)))

;;; Build / run / devices ----------------------------------------------------------

(fn build [opts]
  (let [p (project)]
    (when p
      (module-task (.. :assemble (capitalize (variant-arg p opts)))))))

;; The APK for this device: the universal one, else the one matching its ABI
(fn apk [metadata serial]
  (let [abi (and (> (length metadata.elements) 1)
                 (vim.trim (vim.fn.system [:adb :-s serial :shell :getprop
                                           :ro.product.cpu.abi])))
        matching (fn [wanted]
                   (accumulate [found nil _ e (ipairs metadata.elements)
                                &until found]
                     (let [filter (. (or e.filters []) 1)]
                       (when (= (?. filter :value) wanted) e))))
        element (or (matching nil) (matching abi))]
    (and element (.. metadata.dir "/" element.outputFile))))

;; Hand a built variant's APK to the Android CLI: `run` installs and launches,
;; `install` only installs.
(fn hand-over [command module variant serial ?done]
  (let [data (output-metadata module variant)
        file (and data (apk data serial))]
    (if file
        (run-task (.. "android " command)
                  [:android :--no-metrics command (.. :--device= serial)
                   (.. :--apks= file)]
                  module
                  {:open-on-failure true
                   :on-complete (fn [status]
                                  (when ?done
                                    (?done (= status :SUCCESS) serial
                                           data.applicationId)))})
        (do
          (notify (.. "No APK found for " variant) vim.log.levels.ERROR)
          (when ?done (?done false))))))

;; Build with Gradle, so that errors land in quickfix, then deploy
(fn deploy [command opts ?done]
  (let [p (project)
        module (and p (android-cli?) (app-module p))]
    (if module
        (let [variant (variant-arg {:root p.root : module} opts)
              task (.. (task-prefix p.root module) ":assemble"
                       (capitalize variant))
              build-then (fn [serial]
                           (gradle [task]
                                   {:on-complete (fn [status]
                                                   (if (= status :SUCCESS)
                                                       ((if (= (type command) :function)
                                                                   command
                                                                   (partial hand-over command))
                                                               module variant serial
                                                               ?done)
                                                       ?done
                                                       (?done false)))}))]
          (devices-store.with-device p.root build-then
            #(when ?done (?done false))))
        (do
          (when p
            (notify "No application module found" vim.log.levels.ERROR))
          (when ?done (?done false))))))

;; :AndroidRun and :AndroidInstall, through Google's deployer (set below)
(var install-build nil)

(fn run-app [opts]
  ;; Builds, installs (delta install) and launches the default activity
  (deploy (partial install-build :run) opts))

(fn install-app [opts]
  (deploy (partial install-build :install) opts))

(fn devices []
  (let [p (project)
        current (and p (devices-store.current p.root))
        lines (icollect [_ d (ipairs (devices-store.connected))]
                (.. (if (= d.serial current) "* " "  ") d.serial
                    (if d.model (.. "  " d.model) "")))]
    (notify (if (= (length lines) 0) "No device or emulator connected"
                (table.concat lines "\n")))))

(fn choose-device []
  (let [p (project)]
    (when p (devices-store.choose p.root))))

(fn set-variant [opts]
  (let [p (project)]
    (when p
      (if (= opts.args "")
          (notify (.. "Variant: "
                      (default-variant {:root p.root
                                        :module (or (app-module p) p.module)})))
          (devices-store.set p.root :variant opts.args)))))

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
        variant (and p (variant-arg p opts))]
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
  (let [p (project)]
    (when p
      (module-task (.. :test (capitalize (variant-arg p opts)) :UnitTest)
                   {:open-on-failure true}))))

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
                                                             (show-viewer))
                                                           nil)}))
               (each [lhs f (pairs {:q close-viewer
                                    :<Esc> close-viewer
                                    :n #(cycle 1)
                                    :p #(cycle -1)
                                    :o #(vim.ui.open path)})]
                 (vim.keymap.set :n lhs f {:buffer buf :nowait true})))))))

(set M.progress progress)

;; Show pictures drawn elsewhere in the viewer, keeping the place in the list
(fn M.show-images [results name]
  (if (not= name preview.name) (set preview.index 1))
  (set preview.name name)
  (set preview.fqn nil)
  (set preview.results results)
  (set preview.index (math.min preview.index (length results)))
  (show-viewer))

(fn M.preview-open? []
  (if (and preview.win (vim.api.nvim_win_is_valid preview.win)) true false))

(fn preview-dir [module]
  (vim.fs.joinpath (vim.fn.stdpath :cache) :compose-preview
                   (vim.fn.sha256 module)))

(fn decode-cli-json [stdout]
  (let [start (if (= (stdout:sub 1 1) "{") 1
                  (let [i (stdout:find "\n{")] (and i (+ i 1))))]
    (when start
      (let [(ok data) (pcall vim.json.decode (stdout:sub start))]
        (when ok data)))))

(fn preview-issues [data severity]
  (let [messages []]
    (fn add [text]
      (when (and (= (type text) :string) (not= text ""))
        (table.insert messages text)))
    (when (= severity :ERROR) (add (and data data.globalError)))
    (each [_ result (ipairs (or (and data data.results) []))]
      (when (= severity :ERROR) (add result.error))
      (when (= (type result.issues) :table)
        (each [_ issue (ipairs result.issues)]
          (when (= issue.severity severity) (add issue.message)))))
    (when (> (length messages) 0) (table.concat messages "\n"))))

(fn cli-error [data res]
  (or (preview-issues data :ERROR)
      (vim.trim (.. (or res.stderr "") "\n" (or res.stdout "")))))

(var pick-preview nil)

;; The CLI doesn't pass compiler errors on, so after a failed render compile the
;; module: errors go to quickfix, and the last picture stays up
(var check-compile nil)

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
                                            (let [warnings (preview-issues data :WARNING)]
                                              (when warnings (notify warnings vim.log.levels.WARN)))
                                            (if (and data (= res.code 0) data.success
                                                     (not (preview-issues data :ERROR))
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
                                                (let [report (fn []
                                                               (if ?fallback
                                                                   (pick-preview module
                                                                                 name)
                                                                   (notify (.. "Preview render failed:\n"
                                                                               (cli-error data
                                                                                          res))
                                                                           vim.log.levels.ERROR)))]
                                                  (progress (.. "Failed to render "
                                                                name)
                                                            :failed)
                                                  (check-compile module report))))))))))

(set check-compile
     (fn [module otherwise]
       (let [p (project)]
         (when p
           (gradle [(.. (task-prefix p.root module) ":compile"
                        (capitalize (default-variant {:root p.root : module}))
                        :Kotlin)]
                   {:quiet true
                    :on-complete (fn [status]
                                   (if (= status :SUCCESS) (otherwise)
                                       (notify "Preview: the module doesn't compile (:copen)"
                                               vim.log.levels.ERROR)))})))))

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
                                                seen {}
                                                all (icollect [_ p (ipairs (or (and data
                                                                                    data.previews)
                                                                               []))]
                                                      (when (not (. seen
                                                                    p.methodFqn))
                                                        (tset seen p.methodFqn
                                                              true)
                                                        p))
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
    (render preview.fqn preview.module preview.name))
  ;; it is an autocmd callback: returning a value would delete it
  nil)

(fn preview-release []
  (when (android-cli?)
    (vim.system [:android :--no-metrics :preview :release] {:text true}
                (vim.schedule_wrap #(notify "Preview renderer released")))))

;;; Reload: build, then Apply Changes -------------------------------------------
;; Google's deployer, the engine of Android Studio's Apply Changes, puts the new
;; code into the running app and restarts the activity (scripts/ApplyChanges.java).
;; When it can't (the app isn't running, or was installed some other way) the APK
;; is installed with it, so the next save applies, and the app restarted.

(local reload-state {:running false :again false :by-hand false :auto false})

;; Restart the activity in front, so you land where you were; else launch the app
;; Start `pkg` afresh, then call `done` with why it crashed, or nil. `am start -W`
;; comes back once the first frame is drawn, or the app has died.
(fn restart-app [serial pkg done]
  (let [adb (fn [...] (vim.fn.system [:adb :-s serial :shell ...]))
        since (crash.now serial)
        activity (or (: (adb :dumpsys :activity :activities) :match
                        (.. "ResumedActivity[^\n]- (" (vim.pesc pkg)
                            "/[%w_.$]+)"))
                     ;; (not monkey, which turns auto-rotate back on)
                     (: (adb :cmd :package :resolve-activity :--brief
                             :-a :android.intent.action.MAIN
                             :-c :android.intent.category.LAUNCHER pkg)
                        :match (.. "(" (vim.pesc pkg) "/[%w_.$]+)")))
        check #(crash.check serial pkg since 1000 done)]
    (if activity
        (vim.system [:adb :-s serial :shell :am :start :-S :-W :-n
                     (.. "'" activity "'")]
                    {:text true :timeout 30000}
                    (vim.schedule_wrap check))
        (check))))

;; Restart, and report how it went: `good`, or that the app crashed
(fn start-and-report [serial pkg good ?done]
  (restart-app serial pkg
               (fn [why]
                 (if why
                     (do
                       (progress "The app crashed" :failed :Android)
                       (notify (.. pkg " crashed: " why) vim.log.levels.ERROR))
                     (progress good :success :Android))
                 (when ?done (?done)))))

(local deployer-version :9.5.3)

;; The deployer's jars, resolved once with the Clojure CLI and remembered
(fn deployer-classpath [done]
  (let [store (.. (vim.fn.stdpath :cache) :/android-deployer- deployer-version)
        saved (read-file store)
        whole? (and saved
                    (accumulate [ok true _ jar (ipairs (vim.split (vim.trim saved) ":"))]
                      (and ok (not= nil (vim.uv.fs_stat jar)))))]
    (if whole? (done (vim.trim saved))
        (not= (vim.fn.executable :clojure) 1) (done nil)
        (let [repo "{\"google\" {:url \"https://dl.google.com/android/maven2/\"}}"
              deps (.. "{com.android.tools.apkdeployer/apkdeployer {:mvn/version \""
                       deployer-version "\"}}")]
          (vim.fn.mkdir (vim.fn.stdpath :cache) :p)
          (progress "Fetching Google's deployer…" :running :Android)
          (vim.system [:clojure :-Sdeps
                       (.. "{:paths [] :mvn/repos " repo " :deps " deps "}") :-Spath]
                      {:cwd (vim.fn.stdpath :cache) :text true}
                      (vim.schedule_wrap (fn [res]
                                           (let [classpath (vim.trim (or res.stdout ""))
                                                 ok (and (= res.code 0)
                                                         (not= classpath ""))]
                                             (when ok
                                               (vim.fn.writefile [classpath] store))
                                             (progress "Google's deployer"
                                                       (if ok :success :failed)
                                                       :Android)
                                             (done (and ok classpath))))))))))

;; The install only an uninstall would get through, which is yours to decide
(fn needs-uninstall [out]
  (let [why (out:match "NEEDS_UNINSTALL ([^\n]*)")]
    (when why
      (.. why " Only uninstalling the app, which deletes its data, gets past this; "
          "not done."))))

;; `command` is the deployer's install or fullswap; `done` gets nil or why not
(fn run-deployer [classpath command serial pkg file done]
  (let [work (.. (vim.fn.stdpath :state) :/android-deploy)]
    (vim.fn.mkdir work :p)
    ((. (require :custom.java-script) :arguments)
     (.. (vim.fn.stdpath :config) :/scripts/ApplyChanges.java) classpath
     (fn [launch]
       (let [args [:java (.. :-Djava.io.tmpdir= work)]]
         (vim.list_extend args launch)
         (vim.list_extend args [command (.. :--device= serial) pkg file])
         (vim.system args {:text true :timeout 120000}
                     (vim.schedule_wrap (fn [res]
                                          (let [out (.. (or res.stdout "")
                                                        (or res.stderr ""))]
                                            (done (when (not= res.code 0)
                                                    (or (needs-uninstall out)
                                                        (out:match "REASON ([^\n]+)")
                                                        (out:match "IllegalStateException: ([^\n]+)")
                                                        (out:match "Error: ([^\n]+)")
                                                        (.. "exit code "
                                                            res.code)))))))))))))

;; The deployer can only apply changes to an install it made: after any other it
;; has to reinstall on the first save. So install with it, where it can be had.
(set install-build
     (fn [command module variant serial ?done]
       (let [data (output-metadata module variant)
             file (and data (apk data serial))
             pkg (?. data :applicationId)
             otherwise #(hand-over command module variant serial ?done)]
         (if (not file) (otherwise)
             (deployer-classpath (fn [classpath]
                                   (if (not classpath) (otherwise)
                                       (do
                                         (progress "Installing…" :running :Android)
                                         (resources.names module file
                                                          (fn [names]
                                         (run-deployer classpath :install serial pkg file
                                                       (fn [why]
                                                         (when (not why)
                                                           (resources.save serial pkg names))
                                                         (if why
                                                             (do
                                                               (progress "Install failed" :failed :Android)
                                                               (notify (.. "Couldn't install: " why)
                                                                       vim.log.levels.ERROR))
                                                             (= command :run)
                                                             (start-and-report serial pkg
                                                                               "Installed and started"
                                                                               #(when ?done
                                                                                  (?done true serial pkg)))
                                                             (progress "Installed" :success :Android))
                                                         (when (and ?done (or why (not= command :run)))
                                                           (?done (not why) serial pkg))))))))))))))

;; The deployer's reason, in words where its own are only a code. Its agent can
;; take the app down with it, and then there is no answer to wait for.
(fn explain [why serial pkg]
  (if (and (why:find :MISSING_AGENT_RESPONSES)
           (= (vim.trim (vim.fn.system [:adb :-s serial :shell :pidof :-s pkg]))
              ""))
      "the app died while Google's deploy agent was applying the change"
      why))

;; Apply `file`, which holds the resources `names`, or do the full run
(fn apply-build [on-save module variant serial pkg file classpath names done]
  (let [report (fn [message status]
                 (progress message status :Android))
        ;; installed by the deployer, so that the next change applies
        reinstall (fn []
                    (run-deployer classpath :install serial pkg file
                                  (fn [failed]
                                    (if failed
                                        (do
                                          (report "Full run failed" :failed)
                                          (notify (.. "Couldn't install: " failed)
                                                  vim.log.levels.ERROR)
                                          (done false))
                                        (do
                                          (resources.save serial pkg names)
                                          (start-and-report serial pkg
                                                            "Reinstalled and restarted"
                                                            #(done true)))))))
        fallback (fn [why]
                   (fallback.decide why on-save reinstall
                                    (fn []
                                      (report "Not applied" :failed)
                                      (done false))))
        resource (resources.changed serial pkg names)]
    (if resource
        ;; said before the deployer is let near the app
        (fallback (.. "a resource was added or removed: " resource))
        (let [since (crash.now serial)]
          (report "Applying changes…" :running)
          (run-deployer classpath :fullswap serial pkg file
                        (fn [why]
                          (if why
                              (fallback (explain why serial pkg))
                              (do
                                (resources.save serial pkg names)
                                (report "Applied changes" :success)
                                ;; said at once; a crash on the new code, when
                                ;; it shows
                                (crash.check serial pkg since 2500
                                             (fn [crashed]
                                               (when crashed
                                                 (report "The app crashed" :failed)
                                                 (notify (.. pkg " crashed: " crashed)
                                                         vim.log.levels.ERROR))))
                                (done true)))))))))

;; (on-save: whether a save asked for this)
(fn apply-changes [on-save module variant serial done]
  (let [data (output-metadata module variant)
        file (and data (apk data serial))
        pkg (?. data :applicationId)
        ;; without the deployer: a plain install, then restart
        plain (fn []
                (hand-over :install module variant serial
                           (fn [ok]
                             (if ok
                                 (start-and-report serial pkg "Reinstalled and restarted"
                                                   #(done true))
                                 (done false)))))]
    (if (not file)
        ;; hand-over says there's no APK
        (plain)
        (deployer-classpath
          (fn [classpath]
            (if (not classpath)
                (fallback.decide "Google's deployer isn't available" on-save plain
                                 (fn []
                                   (progress "Not applied" :failed :Android)
                                   (done false)))
                (resources.names module file
                                 (fn [names]
                                   (apply-build on-save module variant serial pkg
                                                file classpath names done)))))))))

;; One reload at a time: saves during it, its full run included, make one more
(var reload nil)
(set reload
     (fn [?opts]
       (let [on-save (= (?. ?opts :on-save) true)]
         (if reload-state.running
             (do
               (set reload-state.again true)
               (when (not on-save) (set reload-state.by-hand true)))
             (do
               (set reload-state.running true)
               (deploy (partial apply-changes on-save) nil
                       (fn []
                         (set reload-state.running false)
                         (when reload-state.again
                           (let [by-hand reload-state.by-hand]
                             (set reload-state.again false)
                             (set reload-state.by-hand false)
                             (reload {:on-save (not by-hand)}))))))))))

(fn toggle-auto-reload []
  (set reload-state.auto (not reload-state.auto))
  (let [group (vim.api.nvim_create_augroup :AndroidReload {:clear true})]
    (when reload-state.auto
      (vim.api.nvim_create_autocmd :BufWritePost
                                   {: group
                                    :pattern [:*.kt :*.java :*.xml]
                                    :callback (fn []
                                                ;; returning a value would delete this autocmd
                                                (when (gradle-root)
                                                  (reload {:on-save true}))
                                                nil)})))
  (notify (.. "Android reload on save "
              (if reload-state.auto :enabled :disabled))))

;;; Logcat -------------------------------------------------------------------------

;; The installed package of the app module's variant: as AGP built it, else read
;; from the build script (with the debug suffix)
(fn application-id [p]
  (let [module (and (not (clojure-app.root p.root)) (app-module p))]
    (if (clojure-app.root p.root)
        (clojure-app.application-id p.root)
        module
      (let [variant (default-variant {:root p.root : module})
            built (output-metadata module variant)
            text (build-script module)
            id (or (text:match "applicationId%s*=?%s*[\"']([%w%._]+)[\"']")
                   (text:match "namespace%s*=?%s*[\"']([%w%._]+)[\"']"))
            suffix (and (: (variant:lower) :find "debug$")
                        (let [block (or (text:match "named%(%s*[\"']debug[\"']%s*%)%s*(%b{})")
                                        (text:match "debug%s*(%b{})"))]
                          (and block
                               (block:match "applicationIdSuffix%s*=?%s*[\"']([%w%._]+)[\"']"))))]
        (or (?. built :applicationId) (and id (.. id (or suffix ""))))))))

;; Jump from "at com.x.Foo.bar(Foo.kt:42)" (or "Foo.kt:42") to the source
(fn logcat-jump [root]
  (let [line (vim.api.nvim_get_current_line)
        (file lnum) (line:match "([%w_$]+%.[kj][ta][va]?a?):(%d+)")
        ;; "at app.ui.home$f.invoke(home.clj:3)": the class names the namespace
        (clj clj-lnum) (line:match "([%w_]+%.cljc?):(%d+)")
        file (or file clj)
        lnum (or lnum clj-lnum)
        ns-path (and clj
                     (let [class (line:match "([%w_.]+)%$")]
                       (and class (.. (class:gsub "%." "/")
                                      (clj:match "%.cljc?$")))))]
    (if (not file)
        (notify "No Foo.kt:NN location on this line" vim.log.levels.WARN)
        (let [found (vim.tbl_filter #(not ($:find "/build/" 1 true))
                                    (vim.fs.find file
                                                 {:path root
                                                  :type :file
                                                  :limit math.huge}))
              exact (if ns-path
                        (vim.tbl_filter #(vim.endswith $ ns-path) found)
                        [])
              matches (if (> (length exact) 0) exact found)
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

(fn logcat-on [p opts serial]
      (let [pkg (if (and opts (not= opts.args "")) opts.args
                    (application-id p))]
        (if (not pkg)
            (notify "Couldn't find the applicationId; use :AndroidLogcat <package>"
                    vim.log.levels.ERROR)
            (let [cmd (if (= (vim.fn.executable :pidcat) 1)
                          [:pidcat :-s serial pkg] ; follows the app across restarts
                          [:sh
                           :-c
                           "pid=$(adb -s \"$2\" shell pidof -s \"$1\" | tr -d '\\r'); if [ -z \"$pid\" ]; then echo \"$1 is not running\"; exit 1; fi; exec adb -s \"$2\" logcat -v color --pid=\"$pid\""
                           :sh
                           pkg
                           serial])]
              (vim.cmd "botright 15split")
              (vim.cmd.enew)
              (vim.fn.jobstart cmd {:term true :cwd p.root})
              (pcall vim.api.nvim_buf_set_name 0 (.. "logcat://" pkg))
              (each [_ lhs (ipairs [:gf :<CR>])]
                (vim.keymap.set :n lhs #(logcat-jump p.root)
                                {:buffer true
                                 :desc "Jump to the source of a stack frame"}))
              (vim.cmd.normal :G)))))

(fn logcat [opts]
  (let [p (project)]
    (when p
      (devices-store.with-device p.root #(logcat-on p opts $)))))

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

(fn M.application-id []
  (let [p (project)]
    (and p (application-id p))))

;; Call `f` with the serial of the current project's device
(fn M.with-device [f]
  (let [p (project)]
    (when p (devices-store.with-device p.root f))))

(fn M.setup []
  ;; The same commands and keys for Gradle and Clojure apps
  (let [either (fn [gradle-fn clojure-name]
                 (fn [opts]
                   (let [root (clojure-root)]
                     (if root
                         ((. clojure-app clojure-name) root opts)
                         (gradle-fn opts)))))
        build (either build :build)
        run-app (either run-app :run)
        install-app (either install-app :install)
        lint (either lint :lint)
        unit-tests (either unit-tests :unit-tests)
        preview-current (either preview-current :preview-current)
        preview-list (either preview-list :preview-list)
        reload (either reload :reload-current)
        reload-fresh (either #(notify "Fresh reload is for Clojure Android apps"
                                     vim.log.levels.WARN)
                             :reload-fresh)
        toggle-reload (either toggle-auto-reload :toggle-reload)
        command vim.api.nvim_create_user_command
        map (fn [lhs rhs desc] (vim.keymap.set :n lhs rhs {: desc}))
        completer (fn [words]
                    (fn [lead]
                      (vim.tbl_filter #(vim.startswith $ lead) words)))
        variant-complete (fn [lead]
                           (let [p {:module (module-dir)}
                                 names [:debug :release]]
                             (when p.module
                               (each [_ f (ipairs (flavors p.module))]
                                 (vim.list_extend names
                                                  [(.. f :Debug)
                                                   (.. f :Release)])))
                             (vim.tbl_filter #(vim.startswith $ lead) names)))]
    (fallback.command)
    (command :AndroidRepl (fn []
                            (let [root (clojure-root)]
                              (if root (clojure-app.repl root)
                                  (notify "The REPL is for Clojure apps" vim.log.levels.WARN))))
             {:desc "Connect Conjure to the running app"})
    (let [group (vim.api.nvim_create_augroup :AndroidClojure {})]
      (vim.api.nvim_create_autocmd [:BufReadPost :BufNewFile]
                                   {: group
                                    :pattern [:*.clj :*.cljc]
                                    :callback #(clojure-app.opened $.buf)})
      (vim.api.nvim_create_autocmd :BufWritePost
                                   {: group
                                    :pattern [:*.clj :*.cljc]
                                    :callback #(clojure-app.saved $.buf)})
      ;; what only a full run brings into a Clojure app
      (vim.api.nvim_create_autocmd :BufWritePost
                                   {: group
                                    :pattern [:*.xml :*.java]
                                    :callback #(clojure-app.saved $.buf)})
      (vim.api.nvim_create_autocmd :BufReadPost
                                   {: group
                                    :pattern [:*.xml :*.java]
                                    :callback #(when (clojure-app.root (vim.api.nvim_buf_get_name $.buf))
                                                 (clojure-app.opened $.buf)
                                                 nil)}))
    ;; New Kotlin files get their package line from the source-set path
    (let [group (vim.api.nvim_create_augroup :KotlinPackageInsert {})]
      (vim.api.nvim_create_autocmd :BufNewFile
                                   {: group
                                    :pattern :*.kt
                                    :callback (fn [args]
                                                (pcall kotlin-tools.maybe-insert-package
                                                       args.buf)
                                                nil)})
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
    (command :AndroidRun run-app
             {:nargs "?"
              :complete variant-complete
              :desc "Build, install and launch on the project's device"})
    (command :AndroidInstall install-app
             {:nargs "?" :complete variant-complete :desc "Build and install"})
    (command :AndroidVariant set-variant
             {:nargs "?"
              :complete variant-complete
              :desc "Show or set the project's build variant"})
    (command :AndroidDevice choose-device
             {:desc "Choose the project's device"})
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
    (map :<leader>Ag #(logcat) "Android: logcat")
    (command :AndroidDocs docs
             {:nargs "*" :desc "Search the official Android docs (Knowledge Base)"})
    (map :<leader>Ad docs "Android: search docs")
    (map :<leader>Ab #(build) "Android: build module")
    (map :<leader>Ar #(run-app) "Android: run app")
    (map :<leader>Al #(lint) "Android: lint")
    (map :<leader>At #(unit-tests) "Android: unit tests")
    (map :<leader>cpp preview-current "Compose: render preview at cursor")
    (map :<leader>cpl preview-list "Compose: pick preview")
    (map :<leader>cpn #(cycle 1) "Compose: next preview image")
    (map :<leader>cpN #(cycle -1) "Compose: previous preview image")
    (map :<leader>cpo
         #(let [r (. preview.results preview.index)]
            (when r (vim.ui.open r.imagePath)))
         "Compose: open preview image externally")
    (map :<leader>cpq close-viewer "Compose: close preview")
    (command :AndroidReloadApply reload
             {:desc "Build and apply changes to the running app"})
    (command :AndroidReloadFresh reload-fresh
             {:desc "Rebuild and restart the Clojure Android app"})
    (command :AndroidReloadToggleAuto toggle-reload
             {:desc "Toggle reload on save"})
    (map :<leader>ala reload "Android: reload app")
    (map :<leader>alf reload-fresh "Android: fresh reload")
    (map :<leader>alt toggle-reload "Android: toggle reload on save")))

M
