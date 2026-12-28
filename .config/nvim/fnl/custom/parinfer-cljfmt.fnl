;; Parinfer beside cljfmt. cljfmt indents what follows a component's leading map
;; two spaces in:
;;
;;   (Column
;;    {:modifier m}
;;     (Row ...))
;;
;; To parinfer a line deeper than a `{` is inside that map, so on open it pulls
;; (Row ...) a column left, and keeps it there. Here parinfer is instead shown the
;; text as it understands it, and what it answers is shifted back: each line keeps
;; its own distance from parinfer's column. Lines you don't edit never move, and
;; opening a file changes nothing.

(local M {})

(local parinfer (require :parinfer))
(local paren-mode parinfer.parenMode)

;; buffer -> {: lines : off}: the text last seen, and each line's distance
(local buffers {})

(fn split [text]
  (vim.split text "\n" {:plain true}))

(fn indent [line]
  (length (line:match "^ *")))

(fn blank? [line]
  (not= nil (line:match "^%s*$")))

(fn reindent [line by]
  (if (or (= by 0) (= (indent line) 0))
      line
      (.. (string.rep " " (math.max 0 (+ (indent line) by)))
          (line:sub (+ (indent line) 1)))))

;; The distances a text already has: how far paren mode would move each line
(fn distances [lines text options]
  (let [result (paren-mode text {:commentChars options.commentChars})
        moved (if result.success (split result.text) lines)]
    (icollect [i line (ipairs lines)]
      (if (blank? line) 0 (- (indent line) (indent (or (. moved i) line)))))))

;; Which lines begin inside a string, where leading spaces are text
(fn in-strings [lines]
  (var inside false)
  (icollect [_ line (ipairs lines)]
    (let [begins inside]
      (var i 1)
      (while (<= i (length line))
        (let [c (line:sub i i)]
          (if (= c "\\") (set i (+ i 1))
              (= c "\"") (set inside (not inside))
              (and (= c ";") (not inside)) (set i (length line))))
        (set i (+ i 1)))
      begins)))

;; The distance of a new line: that of the lines at
;; its column, else of the form it is in
(fn distance-for [lines off strings i]
  (let [column (indent (. lines i))
        usable (fn [j]
                 (and (. off j) (not (. strings j)) (not (blank? (. lines j)))))
        ;; the nearest line that way at `column`, before leaving the form
        beside (fn [step]
                 (var j (+ i step))
                 (var found nil)
                 (while (and (not found) (. lines j)
                             (or (not (usable j)) (>= (indent (. lines j)) column)))
                   (when (and (usable j) (= (indent (. lines j)) column))
                     (set found (. off j)))
                   (set j (+ j step)))
                 found)
        above (fn []
                (var j (- i 1))
                (while (and (> j 0)
                            (not (and (usable j)
                                      (<= (indent (. lines j)) column))))
                  (set j (- j 1)))
                j)]
    (if (= column 0)
        0
        (or (beside -1) (beside 1)
            (let [j (above)
                  line (or (. lines j) "")
                  head (or (. lines (- j 1)) "")]
              ;; the first child after a component's leading map
              (if (and (= column (+ (indent line) 1)) (line:match "^ *{")
                       (head:match "^ *%(%u[^%s%./]*%s*$"))
                  1
                  (or (. off j) 0)))))))

;; The distances of `lines`, carried over from the text seen before. A line that
;; was there keeps its own, so re-indenting it moves it as far for parinfer.
(fn carry [before lines]
  (let [off []
        old before.lines
        hunks (vim.text.diff (.. (table.concat old "\n") "\n")
                             (.. (table.concat lines "\n") "\n")
                             {:result_type :indices})
        text #($:match "^%s*(.-)$")]
    (var i 1)
    (var j 1)
    ;; unchanged lines, up to the new line `stop`
    (fn unchanged [stop]
      (while (< i stop)
        (tset off i (. before.off j))
        (set i (+ i 1))
        (set j (+ j 1))))
    (each [_ [start-a count-a start-b count-b] (ipairs hunks)]
      (unchanged (if (= count-b 0) (+ start-b 1) start-b))
      (let [first (if (= count-a 0) (+ start-a 1) start-a)]
        (for [k 0 (- count-b 1)]
          (let [line (text (. lines (+ start-b k)))]
            (when (not= line "")
              ;; the same text, else the line in the same place
              (for [n first (+ first count-a -1)]
                (when (and (not (. off (+ start-b k))) (= (text (. old n)) line))
                  (tset off (+ start-b k) (. before.off n))))
              (when (and (not (. off (+ start-b k))) (= count-a count-b))
                (tset off (+ start-b k) (. before.off (+ first k)))))))
        (set i (+ i count-b))
        (set j (+ first count-a))))
    (unchanged (+ (length lines) 1))
    ;; the lines that are new
    (let [strings (in-strings lines)]
      (for [k 1 (length lines)]
        (when (not (. off k))
          (tset off k (if (or (. strings k) (= (indent (. lines k)) 0))
                          0
                          (distance-for lines off strings k))))))
    off))

(fn remember [buf lines off]
  (tset buffers buf {: lines : off}))

(fn resync [buf]
  (let [lines (vim.api.nvim_buf_get_lines buf 0 -1 true)]
    (remember buf lines
              (distances lines (table.concat lines "\n") {:commentChars [";"]}))))

(fn wrap [mode paren?]
  (fn [text options]
    (let [buf (vim.api.nvim_get_current_buf)
          lines (split text)
          before (. buffers buf)
          same {: text :success true :cursorX options.cursorX
                :cursorLine options.cursorLine :tabStops []}]
      (if (or (and before (= text (table.concat before.lines "\n")))
              ;; the pass on opening: the file stays as it is
              (and paren? (not before)))
          (do
            (when (not before)
              (remember buf lines (distances lines text options)))
            same)
          (let [off (if before
                        (carry before lines)
                        (distances lines text options))
                at (fn [n] (or (. off n) 0))
                shifted (fn [x n by]
                          (if x (math.max 1 (+ x (* by (at n)))) x))
                normal (icollect [i line (ipairs lines)]
                         (reindent line (- (at i))))
                request (vim.tbl_extend :force options
                                        {:cursorX (shifted options.cursorX
                                                           options.cursorLine -1)
                                         :prevCursorX (shifted options.prevCursorX
                                                               options.prevCursorLine
                                                               -1)
                                         :changes (icollect [_ c (ipairs (or options.changes
                                                                             []))]
                                                    (vim.tbl_extend :force c
                                                                    {:x (shifted c.x
                                                                                 c.lineNo
                                                                                 -1)}))})
                result (mode (table.concat normal "\n") request)
                view (icollect [i line (ipairs (split result.text))]
                       (reindent line (at i)))]
            (set result.text (table.concat view "\n"))
            (set result.cursorX
                 (shifted result.cursorX result.cursorLine 1))
            (when result.error
              (set result.error.x
                   (shifted result.error.x result.error.lineNo 1)))
            (set result.tabStops
                 (icollect [_ stop (ipairs (or result.tabStops []))]
                   (vim.tbl_extend :force stop
                                   {:x (shifted stop.x options.cursorLine 1)
                                    :argX (shifted stop.argX options.cursorLine 1)})))
            ;; an unbalanced answer is the input again: keep what is known
            (if result.success
                (remember buf view off)
                (set result.text text))
            result)))))

;; Call before nvim-parinfer loads its setup module, which holds on to the modes
(fn M.setup []
  (set parinfer.parenMode (wrap parinfer.parenMode true))
  (set parinfer.indentMode (wrap parinfer.indentMode false))
  (set parinfer.smartMode (wrap parinfer.smartMode false))
  (let [group (vim.api.nvim_create_augroup :ParinferCljfmt {})
        lisp? (fn [buf] (not= nil (. buffers buf)))]
    ;; read again from disk: as on opening
    (vim.api.nvim_create_autocmd [:BufReadPre :BufUnload]
                                 {: group
                                  :callback (fn [ev]
                                              (tset buffers ev.buf nil)
                                              nil)})
    ;; saving formats the buffer, and undo goes back: take the text as it is
    (vim.api.nvim_create_autocmd :BufWritePost
                                 {: group
                                  :callback (fn [ev]
                                              (when (lisp? ev.buf)
                                                (resync ev.buf))
                                              nil)})
    (vim.api.nvim_create_autocmd :TextChanged
                                 {: group
                                  :callback (fn [ev]
                                              (when (lisp? ev.buf)
                                                (let [tree (vim.fn.undotree)]
                                                  (when (not= tree.seq_cur
                                                              tree.seq_last)
                                                    (resync ev.buf))))
                                              nil)})))

M
