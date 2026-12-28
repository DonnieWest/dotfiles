;; Run the Java files in scripts/ compiled. `java File.java` compiles on every
;; start, which takes about a second; so compile once into Neovim's cache, and
;; launch from source as before when that can't be done.

(local M {})

(local versions {})
(local failed {})

;; `java -version`, asked once for each java binary
(fn java-version [java done]
  (let [stat (vim.uv.fs_stat java)
        id (.. java ":" (or (?. stat :mtime :sec) 0))]
    (if (. versions id) (done (. versions id))
        (vim.system [java :-version] {:text true}
                    (vim.schedule_wrap (fn [res]
                                         (when (= res.code 0)
                                           (tset versions id
                                                 (.. (or res.stdout "")
                                                     (or res.stderr ""))))
                                         (done (. versions id))))))))

;; The javac beside `java`, so that the two agree on the class file version
(fn javac-for [java]
  (let [beside (.. (vim.fs.dirname java) :/javac)]
    (if (= (vim.fn.executable beside) 1) beside
        (= (vim.fn.executable :javac) 1) (vim.fn.exepath :javac))))

;; Compile into a directory of its own and rename it into place, so that another
;; Neovim sees all of it or nothing
(fn compile [javac script classpath dir class done]
  (let [temp (.. dir :.tmp- (vim.uv.os_getpid) "-" (vim.uv.hrtime))
        command [javac :-proc:none :-encoding :utf8 :-d temp]]
    (when classpath (vim.list_extend command [:-cp classpath]))
    (table.insert command script)
    (vim.fn.mkdir temp :p)
    (vim.system command {:text true :timeout 60000}
                (vim.schedule_wrap (fn [res]
                                     (when (and (= res.code 0)
                                                (not (vim.uv.fs_rename temp dir))
                                                (not (vim.uv.fs_stat class)))
                                       ;; what's in the way has lost its class
                                       (vim.fn.delete dir :rf)
                                       (vim.uv.fs_rename temp dir))
                                     (vim.fn.delete temp :rf)
                                     (done (not= nil (vim.uv.fs_stat class))))))))

;; Call `done` with what follows `java` on the command line to run `script`
(fn M.arguments [script classpath done]
  (let [source-launch #(done (if classpath
                                 [:-cp classpath script]
                                 [script]))
        java (vim.uv.fs_realpath (vim.fn.exepath :java))
        javac (and java (javac-for java))
        file (io.open script :r)
        source (and file (file:read :*a))]
    (when file (file:close))
    (if (not (and javac source))
        (source-launch)
        (java-version java
                      (fn [version]
                        (if (not version)
                            (source-launch)
                            (let [name (vim.fn.fnamemodify script ":t:r")
                                  key (: (vim.fn.sha256 (table.concat [source
                                                                       version
                                                                       (or classpath
                                                                           "")]
                                                                      "\n"))
                                         :sub 1 16)
                                  dir (.. (vim.fn.stdpath :cache) :/java/ name
                                          "-" key)
                                  class (.. dir "/" name :.class)
                                  run #(done [:-cp
                                              (if classpath
                                                  (.. dir ":" classpath)
                                                  dir)
                                              name])]
                              (if (vim.uv.fs_stat class) (run)
                                  (. failed key) (source-launch)
                                  (compile javac script classpath dir class
                                           (fn [ok]
                                             (if ok
                                                 (run)
                                                 (do
                                                   (tset failed key true)
                                                   (source-launch)))))))))))))

M
