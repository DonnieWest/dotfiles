;; What happens when a reload can't be applied: a full run (build, install over the
;; app keeping its data, restart), as Android Studio's "run fallback for Apply
;; Changes".
;;
;;   vim.g.android_reload_fallback          "run" (default) or "prompt"
;;   vim.g.android_reload_fallback_on_save  the same for reload on save, if it
;;                                          should differ

(local M {})

(local modes [:run :prompt])

(fn notify [msg ?level]
  (vim.notify msg (or ?level vim.log.levels.INFO) {:title :Android}))

;; Anything but "run" asks: a mistyped value shouldn't restart the app unasked
(fn M.mode [on-save]
  (let [mode (or (and on-save vim.g.android_reload_fallback_on_save)
                 vim.g.android_reload_fallback :run)]
    (if (= mode :run) :run :prompt)))

;; Call `go` for the full run that `why` calls for, or `cancel` if you say no.
;; Exactly one of them is called, and `why` is said before either.
(fn M.decide [why on-save go cancel]
  (let [why (vim.trim (pick-values 1 (why:gsub "%s+" " ")))
        run (fn []
              (notify (.. "Full run: " why))
              (go))]
    (if (= (M.mode on-save) :run)
        (run)
        (vim.ui.select [:Run :Cancel]
                       {:prompt (.. "Can't apply (" why "). Full run?")}
                       (fn [choice]
                         (if (= choice :Run)
                             (run)
                             (do
                               (notify (.. "Not applied: " why)
                                       vim.log.levels.WARN)
                               (cancel))))))))

;; :AndroidReloadFallback [run|prompt], for this session
(fn M.command []
  (vim.api.nvim_create_user_command :AndroidReloadFallback
                                    (fn [{:args mode}]
                                      (if (= mode "")
                                          (notify (.. "Reload fallback: "
                                                      (M.mode false) ", on save "
                                                      (M.mode true)))
                                          (vim.tbl_contains modes mode)
                                          (do
                                            (set vim.g.android_reload_fallback
                                                 mode)
                                            (set vim.g.android_reload_fallback_on_save
                                                 nil)
                                            (notify (.. "Reload fallback: " mode)))
                                          (notify "Use run or prompt"
                                                  vim.log.levels.ERROR)))
                                    {:nargs "?"
                                     :complete (fn [lead]
                                                 (vim.tbl_filter #(vim.startswith $
                                                                                  lead)
                                                                 modes))
                                     :desc "Full run when a reload can't be applied: run or ask first"}))

M
