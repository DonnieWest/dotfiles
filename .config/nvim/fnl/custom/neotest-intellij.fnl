;; Neotest adapter for Kotlin/Java (JVM and Android) Gradle projects.
;; - Discovery: kotlin_lsp (JetBrains' IntelliJ server) `discoverTestsInFile`,
;;   which understands JUnit 4/5, nested classes and Kotlin backtick names.
;; - Running: the project's own Gradle tasks (unit tests: `--tests` filters;
;;   instrumented tests: the instrumentation runner `class` argument).
;; - Results: Gradle's JUnit XML reports.
;; - Debugging (`strategy = "dap"`, unit tests): Gradle `--debug-jvm` + the
;;   JDWP attach (adapter `jdwp`, see plugins/dap.fnl).

(local nio (require :nio))
(local Tree (. (require :neotest.types) :Tree))

(local adapter {:name :neotest-intellij})

(local root-markers [:settings.gradle.kts :settings.gradle :gradlew])

(fn adapter.root [dir]
  (vim.fs.root dir root-markers))

(fn adapter.filter_dir [name]
  (not (vim.tbl_contains [:build :.gradle :.git :.idea :node_modules :out]
                         name)))

(fn adapter.is_test_file [path]
  (and (or (vim.endswith path :.kt) (vim.endswith path :.java))
       (not= nil (path:find "/src/[^/]*[Tt]est[^/]*/"))))

;;; LSP ------------------------------------------------------------------------

(fn find-client [path]
  (accumulate [found nil _ c (ipairs (vim.lsp.get_clients {:name :kotlin_lsp}))
               &until found]
    (when (and c.root_dir (vim.startswith path c.root_dir)) c)))

;; A server that is up for another project will never know this file.
(fn foreign-file? [path]
  (let [clients (vim.lsp.get_clients {:name :kotlin_lsp})]
    (and (> (length clients) 0) (= (find-client path) nil))))

(fn lsp-discover [path]
  ;; Waits (asynchronously) for the server to start and finish importing.
  (var result nil)
  (var tries 0)
  (while (and (= result nil) (< tries 90)
              (not (do (nio.scheduler) (foreign-file? path))))
    (set tries (+ tries 1))
    (nio.scheduler)
    (let [client (find-client path)]
      (if (not (and client client.initialized))
          (nio.sleep 2000)
          (let [future (nio.control.future)]
            (client:request :workspace/executeCommand
                            {:command :intellij.jvm.discoverTestsInFile
                             :arguments [{:uri (vim.uri_from_fname path)}]}
                            (fn [err res] (future.set (if err false (or res [])))))
            (let [items (future.wait)]
              (nio.scheduler)
              ;; empty while the project is still importing/indexing
              (if (and items
                       (or (> (length items) 0) (= (vim.lsp.status) "")))
                  (set result items)
                  (nio.sleep 2000)))))))
  result)

;;; Discovery ------------------------------------------------------------------

(local decl-types {:function_declaration true
                   :class_declaration true
                   :object_declaration true
                   :method_declaration true
                   :interface_declaration true
                   :enum_declaration true})

;; Widen the server's identifier ranges to the whole declaration.
(fn full-ranges [path items]
  (nio.scheduler)
  (let [ranges {}
        lang (if (vim.endswith path :.kt) :kotlin :java)
        text (table.concat (vim.fn.readfile path) "\n")
        (ok parser) (pcall vim.treesitter.get_string_parser text lang)
        tree-root (and ok (: (. (parser:parse) 1) :root))]
    (each [_ it (ipairs items)]
      (let [{:start s :end e} it.range]
        (var node (and tree-root
                       (tree-root:named_descendant_for_range s.line s.character
                                                             s.line
                                                             s.character)))
        (while (and node (not (. decl-types (node:type))))
          (set node (node:parent)))
        (tset ranges it.id
              (if node
                  (let [(sr sc er ec) (node:range)] [sr sc er ec])
                  [s.line s.character e.line e.character]))))
    ranges))

(fn adapter.discover_positions [path]
  (let [items (lsp-discover path)]
    (when (and items (> (length items) 0))
      (let [ranges (full-ranges path items)
            line-count (length (vim.fn.readfile path))
            root [{:type :file
                   :path path
                   :name (vim.fs.basename path)
                   :id path
                   :range [0 0 line-count 0]}]
            nodes {}]
        (each [_ it (ipairs items)]
          (tset nodes it.id [{:type (if (= it.kind :TEST) :test :namespace)
                              :id it.id
                              :name it.displayName
                              :path path
                              :range (. ranges it.id)
                              :module it.moduleName}]))
        (each [_ it (ipairs items)]
          (table.insert (or (and it.parentId (. nodes it.parentId)) root)
                        (. nodes it.id)))
        (Tree.from_list root #$.id)))))

;;; Running ----------------------------------------------------------------------

;; "Project.app.debugUnitTest" -> Gradle task testDebugUnitTest, etc.
(fn gradle-task [module-name]
  (let [source-set (or (module-name:match "%.([^.]+)$") module-name)
        cap (pick-values 1 (source-set:gsub "^%l" string.upper))]
    (if (vim.endswith source-set :UnitTest) (.. :test cap)
        (vim.endswith source-set :AndroidTest) (.. :connected cap)
        source-set)))

(fn module-dir [path root]
  (let [m (vim.fs.root path [:build.gradle.kts :build.gradle])]
    (if (and m (vim.startswith m root)) m root)))

(fn task-path [root module task]
  (if (= module root)
      (.. ":" task)
      (.. ":" (pick-values 1 (: (module:sub (+ (length root) 2)) :gsub "/" ":"))
          ":" task)))

;; What to run: the test/namespace itself, or the top-level classes below it
(fn targets [tree]
  (let [pos (tree:data)]
    (if (or (= pos.type :test) (= pos.type :namespace))
        [pos]
        (icollect [_ node (tree:iter_nodes)]
          (let [p (node:data)
                parent (node:parent)]
            (when (and (= p.type :namespace) parent
                       (= (. (parent:data) :type) :file))
              p))))))

(fn gradlew [root]
  (let [w (.. root :/gradlew)]
    (if (= (vim.fn.executable w) 1) w :gradle)))

(fn results-dir [module task]
  (if (vim.startswith task :connected)
      (.. module :/build/outputs/androidTest-results/connected)
      (.. module :/build/test-results/ task)))

(fn wait-for-debugger [cmd root output]
  ;; Start Gradle ourselves; neotest's dap strategy only runs the DAP session.
  (let [done (nio.control.future)
        ready (nio.control.future)
        f (io.open output :w)]
    (nio.scheduler)
    (vim.fn.jobstart cmd
                     {:cwd root
                      :on_stdout (fn [_ data]
                                   (each [_ line (ipairs data)]
                                     (f:write line "\n")
                                     (when (and (not (ready.is_set))
                                                (line:find "Listening for transport dt_socket"))
                                       (ready.set true))))
                      :on_exit (fn [_ code]
                                 (f:close)
                                 (when (not (ready.is_set)) (ready.set false))
                                 (done.set code))})
    (values (ready.wait) done)))

(fn adapter.build_spec [args]
  (let [tree args.tree
        path (. (tree:data) :path)
        root (adapter.root (vim.fs.dirname path))
        groups {}
        order []]
    (when root
      (each [_ pos (ipairs (targets tree))]
        (let [module (module-dir pos.path root)
              task (gradle-task (or pos.module :test))
              key (.. module "\0" task)]
          (when (not (. groups key))
            (tset groups key {: module : task :ids []})
            (table.insert order key))
          (table.insert (. groups key :ids) pos.id)))
      (icollect [_ key (ipairs order)]
        (let [{: module : task : ids} (. groups key)
              android? (vim.startswith task :connected)
              cmd [(gradlew root) :--console=plain (task-path root module task)]
              debug? (and (= args.strategy :dap) (not android?))]
          (if android?
              (table.insert cmd
                            (.. "-Pandroid.testInstrumentationRunnerArguments.class="
                                (table.concat ids ",")))
              (each [_ id (ipairs ids)]
                (table.insert cmd :--tests)
                (table.insert cmd (pick-values 1 (id:gsub "#" ".")))))
          (table.insert cmd :--rerun)
          (when debug? (table.insert cmd :--debug-jvm))
          ;; instrumented tests would otherwise run on every connected device
          (var env nil)
          (when android?
            (nio.scheduler)
            (let [serial ((. (require :custom.android-device) :current) root)]
              (assert serial "Choose a device first (:AndroidDevice)")
              (set env {:ANDROID_SERIAL serial})))
          (let [context {: module
                         : task
                         :results (results-dir module task)
                         :start (os.time)}]
            (if debug?
                (let [output (vim.fn.tempname)
                      (ready done) (wait-for-debugger cmd root output)]
                  (set context.done done)
                  (set context.output output)
                  (when ready
                    {:command cmd
                     :cwd root
                     : context
                     :strategy {:type :jdwp
                                :request :attach
                                :name "Debug test"
                                :projectRoot root
                                :hostName "127.0.0.1"
                                :port 5005
                                :timeout 30000}}))
                {:command cmd :cwd root : context : env})))))))

;;; Results -----------------------------------------------------------------------

(fn xml-decode [s]
  (pick-values 1
               (-> s
                   (: :gsub "&quot;" "\"")
                   (: :gsub "&apos;" "'")
                   (: :gsub "&lt;" "<")
                   (: :gsub "&gt;" ">")
                   (: :gsub "&#10;" "\n")
                   (: :gsub "&amp;" "&"))))

(fn attr [attrs key]
  (let [v (attrs:match (.. "%s" key "=\"(.-)\""))]
    (and v (xml-decode v))))

(fn normalize [id]
  (pick-values 1 (: (id:gsub "%$" ".") :gsub "%(%)$" "")))

;; Parse every TEST-*.xml written since the run started.
(fn parse-case [xml attrs closing e]
  (let [body (if (= closing "/")
                 ""
                 (let [close (xml:find "</testcase>" e true)]
                   (if close (xml:sub (+ e 1) (- close 1)) "")))
        problem (or (body:match "<failure(.-)</failure>")
                    (body:match "<error(.-)</error>"))]
    {:key (normalize (.. (or (attr attrs :classname) "") "#"
                         (or (attr attrs :name) "")))
     :status (if problem :failed (body:find "<skipped") :skipped :passed)
     :message (and problem
                   (xml-decode (or (problem:match "message=\"(.-)\"")
                                   (problem:match ">([^\n]*)") "")))
     :trace (and problem (xml-decode problem))}))

(fn parse-file [file cases]
  (let [xml (table.concat (vim.fn.readfile file) "\n")]
    (var pos 1)
    (var done false)
    (while (not done)
      (let [(s e attrs closing) (xml:find "<testcase(%s[^>]-)(/?)>" pos)]
        (if (not s)
            (set done true)
            (let [tc (parse-case xml attrs closing e)]
              (tset cases tc.key tc)
              (set pos (+ e 1))))))))

(fn parse-reports [dir since]
  (let [cases {}]
    (each [_ file (ipairs (vim.fn.globpath dir "**/TEST-*.xml" false true))]
      (let [stat (vim.uv.fs_stat file)]
        (when (and stat (>= stat.mtime.sec (- since 1)))
          (parse-file file cases))))
    cases))

(fn adapter.results [spec result tree]
  (when spec.context.done
    (spec.context.done.wait))
  (nio.scheduler)
  (let [cases (parse-reports spec.context.results spec.context.start)
        output (or spec.context.output result.output)
        results {}]
    ;; tests
    (each [_ node (tree:iter_nodes)]
      (let [pos (node:data)
            tc (and (= pos.type :test) (. cases (normalize pos.id)))]
        (when tc
          (let [file (vim.fs.basename pos.path)
                line (and tc.trace
                          (tc.trace:match (.. (vim.pesc file) ":(%d+)")))]
            (tset results pos.id
                  {:status tc.status
                   :short tc.message
                   : output
                   :errors (when (= tc.status :failed)
                             [{:message (or tc.message "failed")
                               :line (and line (- (tonumber line) 1))}])})))))
    ;; namespaces and files: aggregate their tests
    (each [_ node (tree:iter_nodes)]
      (let [pos (node:data)]
        (when (not= pos.type :test)
          (var any false)
          (var failed false)
          (each [_ child (node:iter_nodes)]
            (let [r (. results (. (child:data) :id))]
              (when (and r (= (. (child:data) :type) :test))
                (set any true)
                (when (= r.status :failed) (set failed true)))))
          (when any
            (tset results pos.id
                  {:status (if failed :failed :passed) : output})))))
    results))

adapter
