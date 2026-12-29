;; Offline Dash docsets as a fallback behind LSP hover (see custom/dasht.fnl).
;; Only defines mappings and commands; dasht itself is looked up lazily.
((. (require :custom.dasht) :setup))
