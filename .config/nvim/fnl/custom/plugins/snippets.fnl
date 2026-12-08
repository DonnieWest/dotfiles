;; nvim-scissors - Snippet management UI
;; Visual editor for creating and managing custom snippets.
;; Snippets in stdpath('config')/snippets are loaded by blink.cmp's builtin
;; `snippets` source (expanded via vim.snippet); scissors hot-reloads them there.
{1 :chrisgrieser/nvim-scissors
 :dependencies [:nvim-telescope/telescope.nvim]
 :config (fn []
           (let [scissors (require :scissors)]
             (scissors.setup {:snippetDir (.. (vim.fn.stdpath :config)
                                              :/snippets)
                              :editSnippetPopup {:height 0.4
                                                 :width 0.6
                                                 :border :rounded}
                              :telescope {:alsoSearchSnippetBody true}})))
 :keys [{1 :<leader>se
         2 (fn []
             (let [scissors (require :scissors)]
               (scissors.editSnippet)))
         :mode [:n :v]
         :desc "Edit snippet"}
        {1 :<leader>sa
         2 (fn []
             (let [scissors (require :scissors)]
               (scissors.addNewSnippet)))
         :mode [:n :v]
         :desc "Add new snippet"}]}
