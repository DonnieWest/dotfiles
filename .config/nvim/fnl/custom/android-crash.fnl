;; Whether the app died just after it was (re)started or given new code, from the
;; device's crash log: a run that ends in a crash should not say it went well.

(local M {})

;; The device's clock now, as `logcat -T` takes it: ask before the (re)start
(fn M.now [serial]
  (let [out (vim.trim (vim.fn.system [:adb :-s serial :shell :date "+%s"]))]
    (and (out:match "^%d+$") (.. out ".000"))))

;; The first line of the exception that ended `pkg`, if its crash is in `log`
(fn M.reason [log pkg]
  (let [name (vim.pesc pkg)
        (_ java) (log:find (.. "Process: " name ", PID: %d+\r?\n"))]
    (if java (log:match "^([^\r\n]*)" (+ java 1))
        (log:find (.. ">>> " name " <<<")) "native crash (see :AndroidLogcat)")))

;; After `delay` ms, call `done` with why `pkg` crashed since `since`, or nil
(fn M.check [serial pkg since delay done]
  (if (not (and pkg since)) (done nil)
      (vim.defer_fn (fn []
                      (vim.system [:adb :-s serial :logcat :-b :crash :-d :-v
                                   :raw :-T since]
                                  {:text true :timeout 10000}
                                  (vim.schedule_wrap (fn [res]
                                                       (done (M.reason (or res.stdout
                                                                           "")
                                                                       pkg))))))
                    delay)))

M
