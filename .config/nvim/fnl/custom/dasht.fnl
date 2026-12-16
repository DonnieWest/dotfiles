;; Offline Dash docsets as a fallback behind LSP hover, built on dasht
;; (https://github.com/sunaku/dasht; the DonnieWest fork adds contrib docsets).
;;
;; Flow:  K -> LSP hover; if no client has anything to say -> docsets -> the
;; builtin 'keywordprg'.  gK always searches docsets (visual: the selection).
;;
;; Docset pages are HTML.  We cut out just the entry's section using the
;; `dashAnchor` markers Dash docsets carry, convert it to Markdown with pandoc
;; and show it with the same markdown float LSP hover uses.  In the viewer:
;;   <CR>/gx follow link   <BS> back   s open in split   q close
;;
;; Options: vim.g.dasht_bin_dir (dir with dasht-* scripts),
;;          vim.g.dasht_window ("float" | "split"),
;;          vim.g.dasht_filetype_docsets (filetype -> list of docset regexes).

(local M {})

(local default-docsets
       {:lua [:^Lua$ :^Neovim$]
        :fennel [:^Lua$ :^Neovim$]
        :vim [:^Vim$ :^Neovim$]
        :sh [:^Bash$ :^Man_Pages$]
        :bash [:^Bash$ :^Man_Pages$]
        :zsh [:^Bash$ :^Man_Pages$]
        :python [:^Python :^Python_3$]
        :javascript [:^JavaScript$ :^NodeJS$]
        :javascriptreact [:^JavaScript$ :^React$ :^NodeJS$]
        :typescript [:^TypeScript$ :^JavaScript$ :^NodeJS$]
        :typescriptreact [:^TypeScript$ :^JavaScript$ :^React$]
        :html [:^HTML$ :^CSS$ :^JavaScript$]
        :css [:^CSS$ :^HTML$]
        :scss [:^Sass$ :^CSS$]
        :rust [:^Rust$]
        :go [:^Go$]
        :c [:^C$]
        :cpp [:^C\+\+$ :^C$]
        :java [:^Java :^Gradle]
        :kotlin [:^Kotlin$ "^Android_\\(Kotlin\\)$" :^Android :^Gradle]
        :groovy [:^Groovy :^Gradle]
        :clojure [:^Clojure$ :^ClojureDocs$ :^ClojureScript$]
        :clojurescript [:^ClojureScript$ :^Clojure$ :^ClojureDocs$]
        :sql [:^PostgreSQL$ :^SQLite$]
        :markdown [:^Markdown$]
        :dockerfile [:^Docker$]
        :nginx [:^Nginx$]})

;; Types whose anchor precedes their members: don't cut the section at the
;; first member's anchor.
(local container-types
       {:Class true
        :Struct true
        :Interface true
        :Protocol true
        :Module true
        :Namespace true
        :Enum true
        :Object true
        :Package true
        :Library true
        :Framework true
        :Guide true
        :Section true
        :Category true
        :Trait true})

(local max-section-lines 600)

(fn decode [s]
  ((if (and vim.uri vim.uri.decode) vim.uri.decode vim.uri_decode) s))

(fn notify [msg ?level]
  (vim.notify msg (or ?level vim.log.levels.INFO) {:title :Dasht}))

;;; Tooling ----------------------------------------------------------------------

(fn bin-dir []
  (let [configured vim.g.dasht_bin_dir
        fallback (vim.fn.expand "~/src/dasht/bin")]
    (if (and configured (= 1 (vim.fn.isdirectory configured))) configured
        (= 1 (vim.fn.executable :dasht-query-line)) nil
        (= 1 (vim.fn.isdirectory fallback)) fallback
        nil)))

(fn run-env []
  (let [dir (bin-dir)]
    (if dir {:PATH (.. dir ":" (or vim.env.PATH ""))} {})))

(fn available? []
  (or (= 1 (vim.fn.executable :dasht-query-line))
      (let [dir (bin-dir)]
        (and dir (= 1 (vim.fn.executable (.. dir :/dasht-query-line)))))))

(fn docsets-for [ft]
  (let [user (or vim.g.dasht_filetype_docsets {})]
    (or (. user ft) (. default-docsets ft) [])))

(fn run [cmd cb ?stdin]
  (vim.system cmd {:text true :env (run-env) :stdin ?stdin}
              (fn [res] (vim.schedule #(cb res)))))

;;; Search terms -----------------------------------------------------------------

;; Candidates from most to least specific: the dotted/qualified expression
;; around the cursor (Array.prototype.map, std::vector, os.path.join), then
;; its last segment, i.e. the plain word.
(fn cursor-terms []
  (let [line (vim.api.nvim_get_current_line)
        col (+ 1 (. (vim.api.nvim_win_get_cursor 0) 2))
        word (vim.fn.expand :<cword>)
        out []]
    (var start col)
    (while (and (> start 1) (: (line:sub (- start 1) (- start 1)) :match "[%w_.:$#]"))
      (set start (- start 1)))
    (var stop col)
    (while (and (<= stop (length line)) (: (line:sub stop stop) :match "[%w_.:$#]"))
      (set stop (+ stop 1)))
    (let [qualified (-> (line:sub start (- stop 1))
                        (: :gsub "^[.:]+" "")
                        (: :gsub "[.:]+$" ""))]
      (when (and (not= qualified "") (not= qualified word))
        (table.insert out qualified))
      (let [last (qualified:match "[%w_$]+$")]
        (when (and last (not= last word) (not= last qualified))
          (table.insert out last))))
    (when (not= word "") (table.insert out word))
    (vim.fn.uniq out)))

(fn visual-text []
  (let [lines (vim.fn.getregion (vim.fn.getpos :v) (vim.fn.getpos ".")
                                {:type (vim.fn.mode)})]
    (vim.trim (table.concat lines " "))))

;;; Search -----------------------------------------------------------------------

(fn parse-results [stdout]
  (let [out []]
    (each [line (stdout:gmatch "[^\n]+")]
      (let [(name docset kind url) (line:match "^(.-)\t(.-)\t(.-)\t(.+)$")]
        (when url
          (let [(path anchor) (url:match "^file://([^#]*)#?(.*)$")]
            (table.insert out
                          {: name
                           : docset
                           :type kind
                           :path (decode path)
                           :anchor (if (= anchor "") nil (decode anchor))
                           :anchor-raw (if (= anchor "") nil anchor)})))))
    out))

(fn rank [results term]
  (let [t (term:lower)
        score (fn [r]
                (let [n (r.name:lower)]
                  (if (= n t) 0
                      (= (n:gsub "%(.*$" "") t) 1
                      (vim.startswith n t) 2
                      3)))]
    (table.sort results
                (fn [a b]
                  (let [sa (score a) sb (score b)]
                    (if (= sa sb) (< a.name b.name) (< sa sb)))))
    results))

;; Query each term in turn until one yields results.
(fn search [terms docsets cb]
  (let [seen {}]
    (fn try [i]
      (if (> i (length terms))
          (cb [] nil)
          (let [term (. terms i)
                cmd (vim.list_extend [:dasht-query-line term] docsets)]
            (run cmd
                 (fn [res]
                   (let [parsed (if (= res.code 0) (parse-results res.stdout) [])
                         uniq []]
                     (each [_ r (ipairs parsed)]
                       (let [key (.. r.docset "\0" r.path "\0" (or r.anchor "")
                                     "\0" r.name)]
                         (when (not (. seen key))
                           (tset seen key true)
                           (table.insert uniq r))))
                     (if (> (length uniq) 0)
                         (cb (rank uniq term) term)
                         (try (+ i 1)))))))))
    (try 1)))

;;; Rendering: HTML -> section -> Markdown ---------------------------------------

(fn read-file [path]
  (let [f (io.open path :rb)]
    (when f
      (let [content (f:read :*a)]
        (f:close)
        content))))

;;; Page cache -------------------------------------------------------------------
;; Entries with an anchor are cut out of the page's HTML (fast).  Entries
;; without one need the whole page converted, which can take seconds for big
;; pages, so those conversions are cached on disk and can be pre-built with
;; :DashtCache.

(fn docsets-dir []
  (or vim.env.DASHT_DOCSETS_DIR
      (.. (or vim.env.XDG_DATA_HOME (vim.fn.expand "~/.local/share"))
          :/dasht/docsets)))

;; Same location the dasht-docsets-cache CLI writes to (shared on purpose).
(fn cache-dir []
  (or vim.env.DASHT_CACHE_DIR
      (.. (or vim.env.XDG_CACHE_HOME (vim.fn.expand "~/.cache")) :/dasht)))

;; DOCSETS/NAME.docset/Contents/Resources/Documents/REL -> CACHE/pages/NAME/REL.md
(fn cache-file [path]
  (let [prefix (.. (docsets-dir) "/")
        (name rel) (if (vim.startswith path prefix)
                       (: (path:sub (+ 1 (length prefix))) :match
                          "^([^/]+)%.docset/Contents/Resources/Documents/(.+)$")
                       nil)]
    (if (and name rel)
        (.. (cache-dir) :/pages/ name "/" rel :.md)
        (.. (cache-dir) :/pages/_other/ (vim.fn.sha256 path) :.md))))

;; a cached page is valid if it is at least as new as its source
(fn fresh? [file path]
  (let [c (vim.uv.fs_stat file)
        h (vim.uv.fs_stat path)]
    (and c h (>= c.mtime.sec h.mtime.sec))))

(fn write-cache [file content]
  (vim.fn.mkdir (vim.fs.dirname file) :p)
  (let [f (io.open file :wb)]
    (when f
      (f:write content)
      (f:close))))

;; HTML page -> GFM text; cb receives (text err).  Cached on disk.
(fn whole-page [path cb ?nice]
  (let [file (cache-file path)
        hit (and file (fresh? file path) (read-file file))
        cmd [:pandoc :--sandbox :-f :html :-t :gfm-raw_html :--wrap=none path]]
    (when (and ?nice (= 1 (vim.fn.executable :nice)))
      (each [i v (ipairs [:nice :-n :15])] (table.insert cmd i v)))
    (if hit (cb hit)
        (run cmd
             (fn [res]
               (if (and (= res.code 0) (not= res.stdout ""))
                   (do (when file (write-cache file res.stdout))
                       (cb res.stdout))
                   (cb nil (or res.stderr "pandoc failed"))))))))

;; Fast path: cut the entry's HTML out of the page before converting it, which
;; keeps huge reference pages (Vim's options.txt is >1MB) from taking seconds.
;; start of the last `<a ` tag at or before POS
(fn tag-start [html pos]
  (let [head (html:sub 1 pos)]
    (head:match "^.*()<a ")))

(fn html-section [html r]
  (var from nil)
  (each [_ a (ipairs [(or r.anchor-raw r.anchor) r.anchor]) &until from]
    (when a
      (set from (or (html:find (.. "name=\"" a "\"") 1 true)
                    (html:find (.. "id=\"" a "\"") 1 true)))))
  (when from
    (let [start (or (tag-start html from) from)
          container? (. container-types r.type)
          marker (if container? (.. "name=\"//apple_ref/" r.type "/") "class=\"dashAnchor\"")
          limit (+ from 150000)
          ;; Anchors often come in runs (aliases such as 'fdo' for 'foldopen'),
          ;; so only stop at an anchor once the entry has some real text.
          nxt (do (var pos (+ from 1))
                  (var found nil)
                  (var tries 0)
                  (while (and (not found) (< tries 50))
                    (let [cand (html:find marker pos true)]
                      (if (or (not cand) (> cand limit))
                          (set tries 50)
                          (let [text (: (html:sub from cand) :gsub "<[^>]*>" "")]
                            (if (> (length (vim.trim text)) 240)
                                (set found cand)
                                (do (set pos (+ cand 1))
                                    (set tries (+ tries 1))))))))
                  found)
          stop (if nxt
                   (or (tag-start html nxt) nxt)
                   (math.min limit (+ (length html) 1)))]
      ;; if the entry begins inside a <pre> block (Vim help), reopen it
      (let [head (html:sub 1 start)
            pre-open (or (head:match "^.*()<pre") 0)
            pre-close (or (head:match "^.*()</pre>") 0)
            prefix (if (> pre-open pre-close) "<pre>" "")]
        (.. "<html><body>" prefix (html:sub start (- stop 1))
            "</body></html>")))))

(fn render [r cb]
  (let [finish (fn [gfm]
                 (let [lines (vim.split (vim.trim gfm) "\n" {:plain true})
                       head [(.. "# " r.name)
                             (.. "*" (or r.docset "") " · " (or r.type "") "*")
                             ""]]
                   (cb (vim.list_extend head lines))))
        html (read-file r.path)
        section (and html r.anchor (html-section html r))]
    (when (and html (not section) (> (length html) 300000)
               (not (fresh? (cache-file r.path) r.path)))
      (notify "Converting a large page (cached after this)..."))
    (if (not html) (cb nil (.. "cannot read " r.path))
        section
        (run [:pandoc :--sandbox :-f :html :-t :gfm-raw_html :--wrap=none]
             (fn [res]
               (if (= res.code 0) (finish res.stdout)
                   (cb nil res.stderr)))
             section)
        (whole-page r.path
                    (fn [text err]
                      (if text
                          (finish (table.concat (vim.list_slice (vim.split text "\n" {:plain true}) 1 max-section-lines)
                                                "\n"))
                          (cb nil err)))))))

;;; Viewer -----------------------------------------------------------------------

(local state {:win nil :history []})

(fn close-viewer []
  (when (and state.win (vim.api.nvim_win_is_valid state.win))
    (vim.api.nvim_win_close state.win true))
  (set state.win nil))

(var show nil)

(fn link-under-cursor []
  (let [line (vim.api.nvim_get_current_line)
        col (+ 1 (. (vim.api.nvim_win_get_cursor 0) 2))]
    (var target nil)
    (var init 1)
    (while (not target)
      (let [(s e text url) (line:find "%[([^%]]*)%]%(([^)]+)%)" init)]
        (if (not s) (set target false)
            (do (when (and (>= col s) (<= col e)) (set target url))
                (set init (+ e 1))))))
    (or target nil)))

(fn follow-link [from]
  (let [url (link-under-cursor)]
    (if (not url) (notify "No link under cursor" vim.log.levels.WARN)
        (url:match "^%a+://") (vim.ui.open url)
        (let [(rel anchor) (url:match "^([^#]*)#?(.*)$")
              dir (vim.fs.dirname from.path)
              path (if (= rel "") from.path
                       (vim.fs.normalize (.. dir "/" (decode rel))))]
          (table.insert state.history from)
          (show {:name (if (= rel "") (or (and (not= anchor "") (decode anchor)) from.name)
                           (vim.fn.fnamemodify path ":t:r"))
                 :docset from.docset
                 :type nil
                 : path
                 :anchor (if (= anchor "") nil (decode anchor))
                 :anchor-raw (if (= anchor "") nil anchor)}
                true)))))

(fn buffer-keys [buf r]
  (let [o {:buffer buf :nowait true :silent true}]
    (vim.keymap.set :n :q close-viewer o)
    (vim.keymap.set :n :<Esc> close-viewer o)
    (vim.keymap.set :n :<CR> #(follow-link r) o)
    (vim.keymap.set :n :gx #(follow-link r) o)
    (vim.keymap.set :n :<BS>
                    (fn []
                      (let [prev (table.remove state.history)]
                        (if prev (show prev true)
                            (notify "No previous page"))))
                    o)
    (vim.keymap.set :n :s
                    (fn []
                      (let [lines (vim.api.nvim_buf_get_lines buf 0 -1 false)]
                        (close-viewer)
                        (vim.cmd "botright new")
                        (let [b (vim.api.nvim_get_current_buf)]
                          (vim.api.nvim_buf_set_lines b 0 -1 false lines)
                          (set vim.bo.filetype :markdown)
                          (set vim.bo.buftype :nofile)
                          (set vim.bo.bufhidden :wipe)
                          (set vim.bo.modifiable false)
                          (vim.api.nvim_buf_set_name b (.. "dasht://" r.name))
                          (vim.keymap.set :n :q :<Cmd>close<CR> {:buffer b})
                          (vim.keymap.set :n :<CR> #(follow-link r) {:buffer b})))
                      nil)
                    o)))

(fn show-lines [lines r ?replace]
  (close-viewer)
  (if (= vim.g.dasht_window :split)
      (do (vim.cmd "botright new")
          (let [b (vim.api.nvim_get_current_buf)]
            (vim.api.nvim_buf_set_lines b 0 -1 false lines)
            (set vim.bo.filetype :markdown)
            (set vim.bo.buftype :nofile)
            (set vim.bo.bufhidden :wipe)
            (set vim.bo.modifiable false)
            (set state.win (vim.api.nvim_get_current_win))
            (buffer-keys b r)))
      (let [(buf win) (vim.lsp.util.open_floating_preview lines :markdown
                                                          {:max_width (math.min 110
                                                                                (- vim.o.columns
                                                                                   6))
                                                           :max_height (math.floor (* vim.o.lines
                                                                                      0.8))
                                                           :focus_id :dasht
                                                           :focusable true
                                                           :wrap true})]
        (set state.win win)
        (vim.api.nvim_set_current_win win)
        (buffer-keys buf r))))

(set show
     (fn [r ?navigating]
       (when (not ?navigating) (set state.history []))
       (render r
               (fn [lines err]
                 (if lines (show-lines lines r)
                     (notify (.. "Could not render " r.path ": " (or err ""))
                             vim.log.levels.ERROR))))))

;;; Entry points ------------------------------------------------------------------

(fn pick [results cb]
  (if (= (length results) 1) (cb (. results 1))
      (vim.ui.select results
                     {:prompt (.. "Docs (" (length results) ")")
                      :format_item (fn [r]
                                     (.. r.name "  [" r.docset
                                         (if r.type (.. " · " r.type) "") "]"))}
                     (fn [choice] (when choice (cb choice))))))

;; Search docsets for TERMS (list). Calls ON-EMPTY if nothing is found.
(fn M.search [terms ?opts]
  (let [opts (or ?opts {})
        docsets (if opts.all [] (docsets-for vim.bo.filetype))]
    (if (not (available?))
        (do (notify "dasht not found; clone it to ~/src/dasht or set vim.g.dasht_bin_dir"
                    vim.log.levels.WARN)
            (when opts.on-empty (opts.on-empty)))
        (search terms docsets
                (fn [results _]
                  (if (= (length results) 0)
                      (if opts.on-empty (opts.on-empty)
                          (notify (.. "No docs for " (table.concat terms ", ")
                                      (if (> (length docsets) 0)
                                          (.. " in " (table.concat docsets " "))
                                          ""))))
                      (pick results #(show $1))))))))

;;; Pre-caching -----------------------------------------------------------------
;; The dasht-docsets-cache CLI does the work (dasht-docsets-install runs it for
;; you); this just runs it in the background from inside Neovim.

(local precache-job {:handle nil})

(fn M.precache-stop []
  (when precache-job.handle
    (precache-job.handle:kill 15)
    (set precache-job.handle nil)))

(fn M.precache [patterns]
  (if precache-job.handle (notify "Pre-caching is already running (:DashtCacheStop)")
      (not (available?)) (notify "dasht not found" vim.log.levels.WARN)
      (do (notify "Pre-caching pages in the background...")
          (set precache-job.handle
               (vim.system (vim.list_extend [:nice :-n :15 :dasht-docsets-cache] patterns)
                           {:text true :env (run-env)}
                           (fn [res]
                             (set precache-job.handle nil)
                             (vim.schedule #(notify (if (= res.code 0) "Pre-caching finished"
                                                        (.. "Pre-caching stopped (" res.code ")"))))))))))

(fn content? [result]
  (let [c (and result result.result result.result.contents)]
    (and c
         (match (type c)
           :string (not= (vim.trim c) "")
           :table (or (and c.value (not= (vim.trim c.value) ""))
                      (and (vim.islist c) (> (length c) 0)))
           _ false))))

(fn builtin-k []
  (let [(ok err) (pcall vim.cmd "normal! K")]
    (when (not ok)
      (notify (: (tostring err) :gsub "^.-:E" "E") vim.log.levels.WARN))))

;; K: LSP hover -> docsets -> keywordprg
(fn M.hover []
  (let [clients (vim.lsp.get_clients {:bufnr 0 :method :textDocument/hover})
        fallback (fn [] (M.search (cursor-terms) {:on-empty builtin-k}))]
    (if (= (length clients) 0) (fallback)
        (let [enc (. clients 1 :offset_encoding)
              params (vim.lsp.util.make_position_params 0 enc)]
          (vim.lsp.buf_request_all 0 :textDocument/hover params
                                   (fn [results]
                                     (var any false)
                                     (each [_ r (pairs results)]
                                       (when (content? r) (set any true)))
                                     (if any (vim.lsp.buf.hover) (fallback))))))))

(fn M.setup []
  (vim.keymap.set :n :K M.hover {:desc "Hover (LSP, then docsets, then keywordprg)"})
  (vim.keymap.set :n :gK #(M.search (cursor-terms)) {:desc "Search Dash docsets"})
  (vim.keymap.set :x :gK
                  (fn []
                    (let [text (visual-text)]
                      (vim.api.nvim_feedkeys (vim.keycode :<Esc>) :nx false)
                      (when (not= text "") (M.search [text]))))
                  {:desc "Search Dash docsets for selection"})
  (vim.api.nvim_create_user_command :Dasht
                                    (fn [o]
                                      (if (= o.args "")
                                          (M.search (cursor-terms) {:all o.bang})
                                          (M.search [o.args] {:all o.bang})))
                                    {:nargs "*"
                                     :bang true
                                     :desc "Search Dash docsets (! = all docsets)"})
  (vim.api.nvim_create_user_command :DashtCache
                                    (fn [o]
                                      (M.precache (if o.bang []
                                                      (> (length o.fargs) 0) o.fargs
                                                      (docsets-for vim.bo.filetype))))
                                    {:nargs "*"
                                     :bang true
                                     :desc "Pre-convert docset pages (no args: filetype docsets, !: all)"})
  (vim.api.nvim_create_user_command :DashtCacheStop M.precache-stop {})
  (vim.api.nvim_create_user_command :DashtInstall
                                    (fn [o]
                                      (vim.cmd "botright split")
                                      (vim.fn.jobstart (vim.list_extend [:dasht-docsets-install
                                                                         :-c]
                                                                        o.fargs)
                                                       {:term true
                                                        :env (run-env)})
                                      (vim.cmd :startinsert))
                                    {:nargs "*"
                                     :desc "Install docsets (incl. user-contributed) in a terminal"}))

M
