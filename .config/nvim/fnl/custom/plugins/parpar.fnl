;; Lisp structural editing: parinfer (smart mode) + paredit, glued by parpar.
;; parpar is the ONLY place nvim-paredit's setup runs: it wraps every paredit
;; edit so parinfer is paused during the edit and re-run in paren mode after.
;; Don't call (require :nvim-paredit).setup anywhere else; a second call
;; replaces these wrapped keymaps with unwrapped ones.
{1 :dundalek/parpar.nvim
 :ft [:clojure :fennel :lisp :scheme]
 :dependencies [{1 :gpanders/nvim-parinfer
                 :init (fn []
                         (set vim.g.parinfer_enabled true)
                         (set vim.g.parinfer_mode :smart))
                 ;; keeps cljfmt's indentation (custom/parinfer-cljfmt.fnl)
                 :config (fn []
                           ((. (require :custom.parinfer-cljfmt) :setup)))}
                :julienvincent/nvim-paredit]
 ;; paredit's own indentor stays off: parpar re-runs parinfer in paren mode
 ;; after each edit, and cljfmt (clojure-lsp) formats on save.
 :opts {:paredit {:indent {:enabled false}}}}
