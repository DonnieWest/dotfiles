;; Just enough nREPL (bencode over TCP) to evaluate forms in a running app,
;; asynchronously and apart from Conjure's session.

(local M {})

(fn encode [value]
  (if (= (type value) :string) (.. (length value) ":" value)
      (= (type value) :number) (.. :i value :e)
      (let [keys (vim.tbl_keys value)]
        (table.sort keys)
        (.. :d (table.concat (icollect [_ k (ipairs keys)]
                               (.. (encode k) (encode (. value k)))))
            :e))))

;; Returns the value starting at `i` and the position after it, or nil when the
;; data is incomplete.
(fn decode [data i]
  (let [c (data:sub i i)]
    (if (= c "") nil
        (= c :i) (let [(s e n) (data:find "^i(-?%d+)e" i)]
                   (when s (values (tonumber n) (+ e 1))))
        (or (= c :l) (= c :d))
        (let [items []]
          (var pos (+ i 1))
          (var done nil)
          (while (and pos (not done))
            (if (= (data:sub pos pos) :e)
                (set done (+ pos 1))
                (let [(v after) (decode data pos)]
                  (when after (table.insert items v))
                  (set pos after))))
          (when done
            (values (if (= c :l) items
                        (let [dict {}]
                          (for [n 1 (length items) 2]
                            (tset dict (. items n) (. items (+ n 1))))
                          dict))
                    done)))
        (let [(s e n) (data:find "^(%d+):" i)]
          (when (and s (>= (length data) (+ e (tonumber n))))
            (values (data:sub (+ e 1) (+ e (tonumber n)))
                    (+ e (tonumber n) 1)))))))

;; Send `messages` (eval ops) one after another to 127.0.0.1:`port`; `done` gets
;; nil, or the error of the first one that failed.
(fn M.eval [port messages ?done ?timeout-ms]
  (let [tcp (vim.uv.new_tcp)
        timer (vim.uv.new_timer)
        finished {:is false}]
    (var buffer "")
    (var index 0)
    (var problem nil)
    (fn finish [err ?values]
      (when (not finished.is)
        (set finished.is true)
        (timer:stop)
        (timer:close)
        (tcp:close)
        (when ?done (vim.schedule #(?done err ?values)))))
    (local results [])
    (fn send-next []
      (set index (+ index 1))
      (if (> index (length messages))
          (finish nil results)
          (let [message (vim.tbl_extend :force
                                        {:op :eval :id (tostring index)}
                                        (. messages index))]
            (tcp:write (encode message)))))
    (fn handle [reply]
      (when reply.value (table.insert results reply.value))
      (when reply.err
        (set problem (.. (or problem "") reply.err)))
      (when (and reply.status (vim.tbl_contains reply.status :done))
        (if (or problem (vim.tbl_contains reply.status :eval-error))
            (finish (or problem "evaluation failed"))
            (send-next))))
    (timer:start (or ?timeout-ms 30000) 0 #(finish "nREPL did not answer"))
    (tcp:connect "127.0.0.1" port
                 (fn [err]
                   (if err (finish err)
                       (do
                         (tcp:read_start (fn [read-err data]
                                           (if (or read-err (not data))
                                               (finish (or read-err
                                                           "the app closed the connection"))
                                               (do
                                                 (set buffer (.. buffer data))
                                                 (var more true)
                                                 (while (and more
                                                             (not finished.is))
                                                   (let [(reply after) (decode buffer
                                                                               1)]
                                                     (if after
                                                         (do
                                                           (set buffer
                                                                (buffer:sub after))
                                                           (handle reply))
                                                         (set more false))))))))
                         (send-next)))))))

M
