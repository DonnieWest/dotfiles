;; Rainbow brackets for lisps. Not lazy-loaded: it attaches to buffers when
;; their filetype is set, and lazy-loading it on BufReadPost missed buffers.
{1 :HiPhish/rainbow-delimiters.nvim
 :lazy false
 :init (fn []
         (set vim.g.rainbow_delimiters
              {:whitelist [:clojure :fennel :lisp :scheme]
               :highlight [:RainbowDelimiterBlue
                           :RainbowDelimiterYellow
                           :RainbowDelimiterGreen
                           :RainbowDelimiterViolet
                           :RainbowDelimiterOrange
                           :RainbowDelimiterCyan]}))}
