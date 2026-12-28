;; Clojure Android apps (android.edn, built by `clojure -T:build`, no Gradle).
;; custom.android sends its commands here when the project is one of these.
;; - build/run/install: the build tool; lint: clj-kondo; tests: deps.edn :test
;; - previews: `clojure -T:build previews`, read back from previews.json
;; - reload on save: `clojure -T:build hot-reload` sends changed functions,
;;   macros and Compose files with 0.0.5 and newer

(local devices-store (require :custom.android-device))
(local nrepl (require :custom.nrepl-client))
(local fallback (require :custom.android-fallback))
(local crash (require :custom.android-crash))

(local M {})

(fn host [] (require :custom.android))

(fn notify [msg ?level]
  (vim.notify msg (or ?level vim.log.levels.INFO) {:title :Android}))

(fn M.root [path]
  (vim.fs.root path :android.edn))

(fn read-file [path]
  (let [f (io.open path :r)]
    (when f
      (let [text (f:read :*a)]
        (f:close)
        text))))

(fn config [root]
  (or (read-file (.. root :/android.edn)) ""))

(fn M.application-id [root]
  (: (config root) :match ":application%-id%s+\"([^\"]+)\""))

(fn dev-tools? [root]
  (not= nil (: (config root) :find ":dev%-tools%s+true")))

;;; What the project's build tool can do -----------------------------------------
;; The released clojure-android-tool (0.0.2) has no `classpath`, `hot-reload` or
;; `previews` task, and its debug app doesn't take redefined functions. Projects
;; still on it get none of what needs those. The tasks are read from the tool that
;; deps.edn resolves to; the Clojure CLI is asked for that once per deps.edn (and
;; starts a JVM only if it has to resolve it anew).

(local tools {})

(fn find-tool [root]
  (when (= (vim.fn.executable :clojure) 1)
    (let [res (: (vim.system [:clojure :-Spath "-T:build"] {:cwd root :text true})
                 :wait 60000)]
      (when (= res.code 0)
        (accumulate [found nil _ entry (ipairs (vim.split (vim.trim res.stdout)
                                                          ":"))
                     &until found]
          (let [path (if (vim.startswith entry "/") entry (.. root "/" entry))
                file (.. path :/clojure_android/build.clj)]
            (if (path:match "clojure%-android%-tool[^/]*%.jar$")
                {:source (. (: (vim.system [:unzip :-p path
                                            :clojure_android/build.clj]
                                           {:text true})
                               :wait)
                            :stdout)}
                (vim.uv.fs_stat file)
                ;; a checkout: read each time, as it changes under us
                {: file})))))))

(fn tool-source [root]
  (let [stat (vim.uv.fs_stat (.. root :/deps.edn))
        stamp (if stat (.. stat.mtime.sec "." stat.mtime.nsec) "")]
    (when (not= (?. tools root :stamp) stamp)
      (tset tools root {: stamp :tool (find-tool root)}))
    (let [tool (. tools root :tool)]
      (and tool (or tool.source (read-file tool.file))))))

(fn M.has? [root task]
  (let [source (tool-source root)]
    (not= nil (and source
                   (source:find (.. "%(defn%s+" (vim.pesc task) "%s"))))))

;; Whether `classes :watch true` also takes `reload` lines (0.0.3)
(fn watch-reloads? [root]
  (let [source (tool-source root)]
    (not= nil (and source (source:find "\"reload\"" 1 true)))))

;; 0.0.5 introduced :fresh and tool-managed reload of functions and macros.
(fn fresh-supported? [root]
  (let [source (tool-source root)]
    (and source (source:find ":fresh true" 1 true))))

;; For a command you asked for: true, or say why not
(fn supported? [root task what]
  (or (M.has? root task)
      (do
        (notify (.. what " needs a newer clojure-android-tool than this project's "
                    "deps.edn uses (no `" task "` task)")
                vim.log.levels.WARN)
        false)))

;; clojure-lsp: analyse the app against what it is built with (android.jar, the
;; AndroidX libraries, compose.api and its clj-kondo hooks)
(fn M.lsp-settings [params config]
  (when (and config.root_dir (M.root config.root_dir)
             (M.has? (M.root config.root_dir) :classpath))
    (set params.initializationOptions
         {:project-specs [{:project-path :android.edn
                           :classpath-cmd [:clojure "-T:build" :classpath]}]
          :source-paths [:src/main/clojure
                         :src/main/compose
                         :src/main/macros
                         :src/preview/clojure
                         :src/preview/compose
                         :test]})))

;;; Build, run, lint, test ------------------------------------------------------

;; The tool takes EDN on its command line, so strings keep their quotes
(fn edn-string [s]
  (.. "\"" s "\""))

(fn tool [root task args ?opts]
  ((. (host) :run-task) (.. "clojure -T:build " task)
                        (vim.list_extend [:clojure "-T:build" task] args) root
                        (or ?opts {:open-on-failure true})))

(fn M.build [root]
  (tool root :apk []))

(var installing nil)

;; Say so if the app dies after it was given new code; `done` gets why, or nil
(fn watch-crash [root serial since ?done]
  (let [app-id (M.application-id root)]
    (crash.check serial app-id since 2500
                 (fn [why]
                   (when why
                     ((. (host) :progress) "The app crashed" :failed :Reload)
                     (notify (.. app-id " crashed: " why) vim.log.levels.ERROR))
                   (when ?done (?done why))))))

(fn deploy [root task serial ?done]
  (let [installed (installing root)
        since (crash.now serial)]
    (tool root task [":serial" (edn-string serial)]
          {:open-on-failure true
           :on-complete (fn [status]
                          (when (= status :SUCCESS)
                            (installed)
                            (M.warm root))
                          (if (and (= status :SUCCESS) (= task :run))
                              (watch-crash root serial since
                                           #(when ?done (?done true $)))
                              ?done
                              (?done (= status :SUCCESS))))})))

(fn M.run [root]
  (devices-store.with-device root #(deploy root :run $)))

(fn M.install [root]
  (devices-store.with-device root #(deploy root :install $)))

(fn M.lint [root]
  (if (= (vim.fn.executable :clj-kondo) 1)
      ((. (host) :run-task) "clj-kondo"
                            (vim.list_extend [:clj-kondo :--lint]
                                             (vim.tbl_filter #(vim.uv.fs_stat (.. root
                                                                                  "/"
                                                                                  $))
                                                             [:src/main
                                                              :src/preview
                                                              :test]))
                            root {:open-on-failure true})
      (notify "clj-kondo not found" vim.log.levels.ERROR)))

(fn M.unit-tests [root]
  (if (: (or (read-file (.. root :/deps.edn)) "") :find ":test%s")
      ((. (host) :run-task) "clojure -M:test" [:clojure "-M:test"] root
                            {:open-on-failure true})
      (notify "No :test alias in deps.edn" vim.log.levels.WARN)))

;;; Previews ---------------------------------------------------------------------

(local previews {:job nil :again nil :filter nil :root nil})

(fn previews-file [root]
  (.. root :/.android/outputs/previews/previews.json))

(fn preview-problems [data]
  (let [items []
        add (fn [problem ?name]
              (when (and problem (not= problem vim.NIL))
                (let [file (if (= problem.file vim.NIL) nil problem.file)]
                  (table.insert items
                                {:filename file
                                 :lnum (if (= problem.line vim.NIL) 1
                                           (or problem.line 1))
                                 :type :E
                                 :text (.. (if ?name (.. ?name ": ") "")
                                           (or problem.message "failed"))}))))]
    (add data.error)
    (each [_ p (ipairs (or data.previews []))]
      (add p.error p.name))
    items))

;; Previews are drawn by one `previews :watch true` process per project, which keeps
;; the renderer warm: a filter per line in, "@done ok" or "@done error" back
(local renderer {:proc nil :root nil :ready false :restart false
                 :request nil :partial "" :output []})

(fn send-request []
  (when (and renderer.ready renderer.request)
    (renderer.proc:write (.. (or renderer.request.filter "") "\n"))))

(fn finish-request [code]
  (let [request renderer.request]
    (when request
      (set renderer.request nil)
      (let [(ok data) (pcall vim.json.decode
                             (or (read-file (previews-file request.root)) ""))]
        (request.done (and ok data)
                      {: code :stdout (table.concat renderer.output "\n")})
        (set renderer.output [])))))

(fn renderer-line [line]
  (if (= line "@ready") (do
                          (set renderer.ready true)
                          (set renderer.output [])
                          (send-request))
      (= line "@done ok") (finish-request 0)
      (= line "@done error") (finish-request 1)
      (= line "@restart") (set renderer.restart true)
      (table.insert renderer.output line)))

(fn renderer-read [chunk]
  (let [lines (vim.split (.. renderer.partial chunk) "\n" {:plain true})]
    (set renderer.partial (table.remove lines))
    (each [_ line (ipairs lines)]
      (renderer-line line))))

(fn start-renderer [root]
  (when renderer.proc
    (renderer.proc:kill :sigterm))
  (set renderer.root root)
  (set renderer.ready false)
  (set renderer.restart false)
  (set renderer.partial "")
  (set renderer.output [])
  (var proc nil)
  (let [read (fn [_ chunk]
               (when chunk
                 (vim.schedule #(when (= renderer.proc proc)
                                  (renderer-read chunk)))))]
    (set proc (vim.system [:clojure "-T:build" :previews ":watch" "true"]
                          {:cwd root :stdin true :text true :stdout read :stderr read}
                          (vim.schedule_wrap (fn [res]
                                               (when (= renderer.proc proc)
                                                 (set renderer.proc nil)
                                                 ;; the tool changed under it
                                                 (if (and renderer.restart renderer.request)
                                                     (start-renderer root)
                                                     (finish-request res.code)))))))
    (set renderer.proc proc)))

;; The one place that knows how previews are drawn: draw those whose name holds
;; `filter`, then call `done` with what previews.json says.
(fn render-previews [root filter done]
  (set renderer.request {: root : filter : done})
  (if (and renderer.proc (= renderer.root root))
      (send-request)
      (start-renderer root)))

(fn show [root filter data res]
  (let [items (if data (preview-problems data) [])
        pictures (icollect [_ p (ipairs (or (and data data.previews) []))]
                   (when (and (= (type p.path) :string)
                              (or (not filter) (p.name:find filter 1 true)))
                     {:imagePath p.path}))
        ok (and (= res.code 0) (= (length items) 0))]
    (if (> (length items) 0)
        (vim.fn.setqflist [] " " {:title "Compose previews" : items})
        (= (. (vim.fn.getqflist {:title 1}) :title) "Compose previews")
        (vim.fn.setqflist [] :r {:title "Compose previews" :items []}))
    ((. (host) :progress) (.. (if ok "Rendered " "Failed to render ")
                              (or filter "previews"))
                          (if ok :success :failed))
    (when (not ok)
      (notify (if (> (length items) 0)
                  (.. "Preview: " (. items 1 :text) " (:copen)")
                  (.. "Preview render failed:\n"
                      (vim.trim (.. (or res.stdout "") (or res.stderr "")))))
              vim.log.levels.ERROR))
    ;; a compile error keeps what is on screen
    (when (and (> (length pictures) 0) (or ok (= data.error vim.NIL)))
      ((. (host) :show-images) pictures (or filter "previews")))))

(var render nil)
(set render
     (fn [root filter]
       (if previews.job
           (set previews.again [root filter])
           (do
             (set previews.job true)
             (set previews.root root)
             (set previews.filter filter)
             ((. (host) :progress) (.. "Rendering " (or filter "previews") "…")
                                   :running)
             (render-previews root filter
                              (fn [data res]
                                (set previews.job nil)
                                (if previews.again
                                    (let [[r f] previews.again]
                                      (set previews.again nil)
                                      (render r f))
                                    (show root filter data res))))))))

;; Names of the composables marked :preview under src/preview
(fn preview-names [root]
  (let [names []]
    (each [_ file (ipairs (vim.fn.globpath (.. root :/src/preview) "**/*.clj"
                                           false true))]
      (each [meta name (: (or (read-file file) "") :gmatch
                          "%(defcompose%s+%^(%b{})%s*([^%s%[%]%(%)]+)")]
        (when (meta:find ":preview" 1 true)
          (table.insert names name))))
    names))

(fn preview-at-cursor []
  (let [(ok node) (pcall vim.treesitter.get_node)]
    (var node (and ok node))
    (while (and node (node:parent) (: (node:parent) :parent))
      (set node (node:parent)))
    (when node
      (let [text (vim.treesitter.get_node_text node 0)
            (meta name) (text:match "^%(defcompose%s+%^(%b{})%s*([^%s%[%]%(%)]+)")]
        (when (and meta (meta:find ":preview" 1 true))
          name)))))

(fn list-previews [root]
  (let [names (preview-names root)]
    (if (= (length names) 0)
        (notify "No composables marked ^{:preview …} under src/preview"
                vim.log.levels.WARN)
        (vim.ui.select names {:prompt "Compose preview:"}
                       (fn [choice] (when choice (render root choice)))))))

(fn M.preview-list [root]
  (when (supported? root :previews "Previews")
    (list-previews root)))

(fn M.preview-current [root]
  (when (supported? root :previews "Previews")
    (let [name (preview-at-cursor)]
      (if name (render root name) (list-previews root)))))

;;; Reload on save ----------------------------------------------------------------

(local reload {:auto true :ports {} :running {} :again {} :loaded {}})
(local namespace (vim.api.nvim_create_namespace :android-reload))

;; Top-level forms of a buffer: [{: text : line : column : head}]. A file that
;; isn't Clojure (a resource, Java) counts as one, so an unchanged save is one too.
(fn clojure? [buf]
  (not= nil (: (vim.api.nvim_buf_get_name buf) :match "%.cljc?$")))

(fn forms [buf]
  (let [(ok parser) (pcall vim.treesitter.get_parser buf :clojure)
        out (if (clojure? buf) []
                [{:text (table.concat (vim.api.nvim_buf_get_lines buf 0 -1 false)
                                      "\n")}])]
    (when (and ok (clojure? buf))
      (let [tree (. (parser:parse) 1)]
        (each [node (: (tree:root) :iter_children)]
          (when (= (node:type) :list_lit)
            (let [(line column) (node:start)
                  text (vim.treesitter.get_node_text node buf)]
              (table.insert out {: text
                                 :line (+ line 1)
                                 :column (+ column 1)
                                 :head (or (text:match "^%(%s*([^%s%(%)]+)") "")}))))))
    out))

;; A form that was only re-indented hasn't changed
(fn unindented [text]
  (pick-values 1 (text:gsub "\n[ \t]+" "\n")))

(fn snapshot [buf]
  (collect [_ form (ipairs (forms buf))]
    (values (unindented form.text) true)))

;; What the running app was built from: the file as opened, then as last reloaded
(fn M.opened [buf]
  (tset reload.loaded buf (snapshot buf))
  (let [path (vim.api.nvim_buf_get_name buf)
        root (M.root path)]
    (when (and root (path:find "/src/main/compose/" 1 true))
      (vim.schedule #(when (devices-store.current root) (M.warm root))))))

;; Call before building for an install: what is on disk now is what the app will
;; hold, so call the result once it's installed. Later saves still count as changes.
(set installing
     (fn [root]
       (let [built (collect [_ buf (ipairs (vim.api.nvim_list_bufs))]
                     (when (and (. reload.loaded buf)
                                (not (. vim.bo buf :modified))
                                (= (M.root (vim.api.nvim_buf_get_name buf)) root))
                       (values buf (snapshot buf))))]
         (fn []
           (each [buf forms (pairs built)]
             (tset reload.loaded buf forms))
           (set reload.ports {})))))

(fn diagnose [buf message line]
  (vim.diagnostic.set namespace buf
                      [{:lnum (- line 1)
                        :col 0
                        : message
                        :source "reload"
                        :severity vim.diagnostic.severity.ERROR}])
  (vim.fn.setqflist [] " "
                    {:title "Android reload"
                     :items [{:bufnr buf :lnum line :type :E :text message}]})
  (notify (.. "Reload failed (:copen): " message) vim.log.levels.ERROR))

;; Forward the app's nREPL socket, once per device and app
(fn port [serial app-id]
  (let [key (.. serial " " app-id)]
    (or (. reload.ports key)
        (let [out (vim.trim (vim.fn.system [:adb :-s serial :forward :tcp:0
                                            (.. "localabstract:" app-id :.nrepl)]))]
          (when (= vim.v.shell_error 0)
            (tset reload.ports key (tonumber out))
            (tonumber out))))))

;; Ask Compose to run every component again, keeping what it remembers
(local recompose
       "(let [field (fn [^Class c n] (doto (.getDeclaredField c n) (.setAccessible true)))
              recomposer (Class/forName \"androidx.compose.runtime.Recomposer\")
              running (.get (field recomposer \"_runningRecomposers\") nil)]
          (doseq [info (.getValue running)
                  :let [owner (.get (field (class info) \"this$0\") info)]
                  composition (.get (field recomposer \"_knownCompositions\") owner)]
            (.invoke (doto (.getDeclaredMethod (class composition) \"invalidateAll\" (make-array Class 0))
                       (.setAccessible true))
                     composition (object-array 0))))")

(fn M.toggle-reload []
  (set reload.auto (not reload.auto))
  (notify (.. "Reload on save " (if reload.auto :enabled :disabled))))

;; A project reloads one thing at a time; what is saved meanwhile waits, a full
;; run included
(var apply-changes nil)

(fn finished [root]
  (tset reload.running root nil)
  (let [waiting (or (. reload.again root) {})
        (buf request) (next waiting)]
    (when buf
      (tset waiting buf nil)
      (if (vim.api.nvim_buf_is_valid buf)
          (apply-changes buf root (= request true) (= request :fresh))
          (finished root)))))

(fn progress [message status]
  ((. (host) :progress) message status :Reload))

;; The full run, or not, as android_reload_fallback says
(fn full-run [root serial why on-save]
  (fallback.decide why on-save
                   #(deploy root :run serial
                            (fn [ok crashed]
                              (when (not crashed)
                                (progress (if ok "Reinstalled and restarted"
                                              "Full run failed")
                                          (if ok :success :failed)))
                              (finished root)))
                   #(finished root)))

;; `sent` is the buffer as it was when the reload began: what was saved since is
;; still to be sent
(fn reloaded [buf root sent ?hidden ?message]
  (when (vim.api.nvim_buf_is_valid buf)
    (vim.diagnostic.reset namespace buf)
    (tset reload.loaded buf sent)
    (progress (or ?message
                  (.. (if ?hidden "Loaded " "Reloaded ")
                      (vim.fs.basename (vim.api.nvim_buf_get_name buf))))
              :success))
  (finished root))

;; The one line of a failed reload's output that says what is wrong
(fn complaint [out]
  (or (out:match "Full run stopped: ([^\n]*)")
      (out:match "Installed, but[^\n]*")
      (out:match "the app crashed: [^\n]+")
      (out:match "Execution error[^\n]*\n([^\n]+)")
      (: (vim.trim out) :match "[^\n]*$")))

(fn failed [buf root out]
  (let [(_ line message) (out:match "error: ([^\n]-):(%d+): ([^\n]*)")]
    (when (vim.api.nvim_buf_is_valid buf)
      (diagnose buf (or message (complaint out)) (or (tonumber line) 1))))
  (finished root))

;; A `classes :watch true` process per project keeps the tool and the compiler
;; loaded, so that a reload doesn't start them again. It takes one line per
;; request and ends each answer with "@done ok" or "@done error"; it ends itself
;; when idle, or saying "@restart" when the tool changed.
(local warm {})

(fn write-next [server]
  (let [request (. server.requests 1)]
    (when (and server.ready request (not request.sent))
      (set request.sent true)
      (server.proc:write (.. request.line "\n")))))

(fn answer [server code]
  (let [request (table.remove server.requests 1)]
    (when request
      (request.done code))
    (write-next server)))

(fn server-line [server line]
  (let [request (. server.requests 1)]
    (if (= line "@ready") (do
                            (set server.ready true)
                            (write-next server))
        (= line "@done ok") (answer server 0)
        (= line "@done error") (answer server 1)
        (= line "@restart") (set server.restart true)
        (and request request.sent) (request.read (.. line "\n")))))

(fn start-server [root requests]
  (let [server {: root : requests :ready false :partial ""}
        read (fn [_ chunk]
               (when chunk
                 (vim.schedule (fn []
                                 (let [lines (vim.split (.. server.partial chunk)
                                                        "\n" {:plain true})]
                                   (set server.partial (table.remove lines))
                                   (each [_ line (ipairs lines)]
                                     (server-line server line)))))))]
    (each [_ request (ipairs requests)]
      (set request.sent false))
    (tset warm root server)
    (set server.proc
         (vim.system [:clojure "-T:build" :classes ":watch" "true"]
                     {:cwd root :stdin true :text true :stdout read :stderr read}
                     (vim.schedule_wrap (fn [res]
                                          (when (= (. warm root) server)
                                            (tset warm root nil)
                                            ;; what it printed last is still queued
                                            (vim.schedule #(if (and server.restart
                                                                    (. server.requests
                                                                       1))
                                                               (start-server root
                                                                             server.requests)
                                                               (each [_ request (ipairs server.requests)]
                                                                 (when (and (not= server.partial
                                                                                  "")
                                                                            request.sent)
                                                                   (request.read server.partial))
                                                                 (request.done (if (= res.code
                                                                                      0)
                                                                                   1
                                                                                   res.code))))))))))
    server))

(fn ask-server [root line read done]
  (let [request {: line : read : done :sent false}
        server (. warm root)]
    (if server
        (do
          (table.insert server.requests request)
          (write-next server))
        (start-server root [request]))))

;; Start the process before it is needed: compiling once loads the compiler
(fn M.warm [root]
  (when (and reload.auto (not (. warm root)) (dev-tools? root)
             (watch-reloads? root))
    (ask-server root "" #nil #nil)))

;; The tool sends changes to the running app, and does the full run itself
;; when they can't be applied
;; (:run) or says why it would have to (:report: status 3 from the command, a
;; "@needs-full-run" line from the warm process).
(local needs-full-run 3)

(fn run-reload [root serial mode read done]
  (let [fresh (= mode :fresh)
        flag (if fresh ":fresh" (= mode :run) ":run" ":report")]
    (if (if fresh (. warm root) (watch-reloads? root))
        (ask-server root (.. "reload " serial " " flag) read done)
        (vim.system [:clojure "-T:build" :hot-reload ":serial"
                     (edn-string serial) (if fresh ":fresh" ":fallback")
                     (if fresh "true" flag)]
                    {:cwd root
                     :text true
                     :stdout (fn [_ chunk]
                               (when chunk (vim.schedule #(read chunk))))
                     :stderr (fn [_ chunk]
                               (when chunk (vim.schedule #(read chunk))))}
                    (vim.schedule_wrap (fn [res] (done res.code)))))))

(fn hot-reload [buf root serial on-save ?fresh]
  (let [mode (if ?fresh :fresh (fallback.mode on-save))
        installed (installing root)
        sent (snapshot buf)
        since (crash.now serial)
        out []
        seen {}
        ;; the reason comes before the build: pass it on as it arrives
        read (fn [chunk]
               (table.insert out chunk)
               (let [why (and (not seen.why) (not= mode :prompt)
                              (: (table.concat out) :match
                                 "Full run: ([^\n]+)\n"))]
                 (when why
                   (set seen.why why)
                   (notify (.. "Full run: " why)))))]
    (run-reload root serial mode read
                (fn [code]
                  (let [text (.. (table.concat out) "\n")
                        hidden (text:match "%((loaded; [^\n]*)%)")
                        why (text:match "@needs%-full%-run ([^\n]+)")]
                    (if (and (= code 0) (or ?fresh seen.why
                                           (text:find "Installed and restarted " 1 true)))
                        (do
                          (installed)
                          (watch-crash root serial since
                                       (fn [crashed]
                                         (when (not crashed)
                                           (progress "Reinstalled and restarted"
                                                     :success))
                                         (finished root))))
                        (= code 0)
                        (do
                          (when hidden (notify hidden))
                          (let [messages (icollect [message (text:gmatch "Hot reload: ([^\n]+)")]
                                           (pick-values 1 (message:gsub " %(loaded; .+%)$" "")))]
                            (reloaded buf root sent hidden
                                      (when (> (length messages) 0)
                                        (.. "Hot reload: " (table.concat messages "; ")))))
                          (watch-crash root serial since))
                        (and (= mode :prompt) (or why (= code needs-full-run)))
                        (full-run root serial
                                  (or why "the change can't be applied") on-save)
                        (failed buf root text)))))))

;; Legacy tools leave function reload to the editor's nREPL connection.
(fn evaluate [buf root serial app-id changed ns-name on-save]
  (let [path (vim.api.nvim_buf_get_name buf)
        to (port serial app-id)
        messages (icollect [_ form (ipairs changed)]
                   {:code form.text
                    :ns (if (= form.head :ns) nil ns-name)
                    :file path
                    :line form.line
                    :column form.column})
        sent (snapshot buf)
        since (crash.now serial)]
    (if (not to)
        (full-run root serial "couldn't reach the app's nREPL" on-save)
        (do
          (table.insert messages {:code recompose})
          (nrepl.eval to messages
                      (fn [err]
                        (if err
                            (let [line (or (tonumber (err:match "%.cljc?:(%d+)"))
                                           (. changed 1 :line))]
                              (tset reload.ports (.. serial " " app-id) nil)
                              (diagnose buf (vim.trim err) line)
                              (finished root))
                            (do
                              (reloaded buf root sent)
                              (watch-crash root serial since)))))))))

;; `buf` was saved (or you asked), and the app is running: get its change in
(fn send-legacy [buf root serial app-id on-save]
  (let [path (vim.api.nvim_buf_get_name buf)
        clojure (clojure? buf)
        all (forms buf)
        loaded (or (. reload.loaded buf) {})
        changed (vim.tbl_filter #(not (. loaded (unindented $.text))) all)
        ns-name (accumulate [found nil _ f (ipairs all) &until found]
                  (f.text:match "^%(ns%s+([%w%.%-_]+)"))]
    (if (= (length changed) 0) (finished root)
        (not (dev-tools? root))
        (full-run root serial "this build has no :dev-tools" on-save)
        (not (M.has? root :hot-reload))
        (full-run root serial "this project's build tool can't reload" on-save)
        (and clojure (not (path:find "/src/main/compose/" 1 true)))
        (evaluate buf root serial app-id changed ns-name on-save)
        (hot-reload buf root serial on-save))))

(fn send [buf root serial app-id on-save]
  (if (and (fresh-supported? root) (dev-tools? root))
      (hot-reload buf root serial on-save)
      (send-legacy buf root serial app-id on-save)))

;; On save only a running app is touched; asked by hand, a stopped one is run
(set apply-changes
     (fn [buf root on-save fresh]
       (let [app-id (M.application-id root)
             running (fn [res serial]
                       (if (not (vim.api.nvim_buf_is_valid buf)) (finished root)
                           (not= (vim.trim (or res.stdout "")) "")
                           (send buf root serial app-id on-save)
                           on-save (finished root)
                           (full-run root serial "the app isn't running" on-save)))
             start (fn [serial]
                     (if fresh
                         (hot-reload buf root serial false true)
                         (vim.system [:adb :-s serial :shell :pidof :-s app-id]
                                     {:text true}
                                     (vim.schedule_wrap #(running $ serial)))))
             choose (fn []
                      (tset reload.running root true)
                      (devices-store.with-device root start #(finished root)))]
         (if (not app-id) nil
             fresh (choose)
             on-save (let [serial (devices-store.current root)]
                       (when serial
                         (tset reload.running root true)
                         (start serial)))
             (choose)))))

(fn M.reload [buf ?on-save ?fresh-root]
  (let [root (or ?fresh-root (M.root (vim.api.nvim_buf_get_name buf)))]
    (if (not root) nil
        (. reload.running root)
        (let [waiting (or (. reload.again root) {})]
          (tset reload.again root waiting)
          (tset waiting buf (if (or ?fresh-root (= (. waiting buf) :fresh)) :fresh
                                (and ?on-save (not= (. waiting buf) false)))))
        (apply-changes buf root (or ?on-save false) (not= ?fresh-root nil)))))

(fn M.reload-current []
  (M.reload (vim.api.nvim_get_current_buf)))

(fn M.reload-fresh [root]
  (if (fresh-supported? root)
      (M.reload (vim.api.nvim_get_current_buf) false root)
      (notify "Fresh reload needs clojure-android-tool 0.0.5 or newer"
              vim.log.levels.WARN)))

;; A file of the project was saved
(fn M.saved [buf]
  (let [path (vim.api.nvim_buf_get_name buf)
        root (M.root path)]
    (when root
      (when (and reload.auto (path:find "/src/main/" 1 true))
        (M.reload buf true))
      (when (and previews.root (= previews.root root)
                 (path:match "%.cljc?$") ((. (host) :preview-open?)))
        (render root previews.filter))))
  ;; it is an autocmd callback: returning a value would delete it
  nil)

;; Evaluate in the running app from the editor. Not with 0.0.2: connecting to its
;; debug app's nREPL crashes the app.
(fn M.repl [root]
  (when (supported? root :hot-reload "The REPL")
    (devices-store.with-device root
      (fn [serial]
        (let [to (port serial (M.application-id root))]
          (if to
              (vim.cmd (.. "ConjureConnect " to))
              (notify "Couldn't forward the app's nREPL" vim.log.levels.ERROR)))))))

M
