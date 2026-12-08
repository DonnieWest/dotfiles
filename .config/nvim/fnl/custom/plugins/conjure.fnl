{1 :Olical/conjure
 :lazy true
 :ft [:clojure :fennel]
 :init (fn [] (set vim.g.conjure_auto_start 0)
         (set vim.g.conjure#filetypes
              [:clojure
               :fennel
               :janet
               :hy
               :julia
               :racket
               :scheme
               :lua
               :lisp
               :python
               :rust
               :sql])
         ;; Conjure's mappings stay off for every other filetype; Clojure
         ;; buffers get them below.
         (set vim.g.conjure#mapping#enable_ft_mappings false)
         ;; Keep K for LSP hover (clojure-lsp); Conjure docs are on <localleader>K.
         (set vim.g.conjure#mapping#doc_word false))
 :config (fn []
           (let [mapping (require :conjure.mapping)
                 group (vim.api.nvim_create_augroup :custom_conjure_clojure {})
                 setup (fn []
                         (mapping.on-filetype)
                         (vim.keymap.set :n :<localleader>K
                                         #((. (require :conjure.eval) :doc-word))
                                         {:buffer true
                                          :desc "Conjure doc for word"})
                         nil)]
             ;; Conjure's default eval/log/nREPL mappings (<localleader>ee,
             ;; <localleader>er, <localleader>cf, …) for Clojure buffers only.
             (vim.api.nvim_create_autocmd :FileType
                                          {: group
                                           :pattern [:clojure :fennel]
                                           :callback setup})
             ;; Lazy-loaded from a Clojure/Fennel buffer: its FileType already fired.
             (when (vim.tbl_contains [:clojure :fennel] vim.bo.filetype)
               (vim.schedule setup))))}
