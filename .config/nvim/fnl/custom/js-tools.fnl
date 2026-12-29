(local M {})
(local fs vim.fs)

(fn M.package-root [buf]
  (or (fs.root buf :package.json) (fs.dirname (vim.api.nvim_buf_get_name buf))))

(fn M.bin [buf name]
  ;; .bin entries are often symlinks, not regular files.
  (local rel (.. :node_modules/.bin/ name))
  (local root (fs.root buf rel))
  (local exe (if root (fs.joinpath root name) (vim.fn.exepath name)))
  (when (= 1 (vim.fn.executable exe)) exe))

(fn manifest [root]
  (local path (fs.joinpath root :package.json))
  (when (vim.uv.fs_stat path)
    (let [(ok data) (pcall #(vim.json.decode (table.concat (vim.fn.readfile path)
                                                           "\n")))]
      (when (and ok (= :table (type data)))
        data))))

(fn manager [buf pkg]
  (local lock (. (fs.find [:pnpm-lock.yaml
                           :yarn.lock
                           :bun.lock
                           :bun.lockb
                           :package-lock.json]
                          {:path (M.package-root buf) :upward true})
                 1))
  (local declared (and (= :string (type pkg.packageManager))
                       (pkg.packageManager:match "^([^@]+)")))
  (or (and (vim.tbl_contains [:pnpm :npm :yarn :bun] declared) declared)
      (match (and lock (fs.basename lock))
        :pnpm-lock.yaml :pnpm
        :yarn.lock :yarn
        :bun.lock :bun
        :bun.lockb :bun
        _ :npm)))

(fn M.project [buf]
  (local root (M.package-root buf))
  (local pkg (or (manifest root) {}))

  (fn uses [name]
    (or (?. pkg :dependencies name) (?. pkg :devDependencies name)
        (?. pkg :peerDependencies name)))

  {: root
   :name pkg.name
   :manager (manager buf pkg)
   :react (uses :react)
   :lit (or (uses :lit) (uses :lit-html) (uses :lit-element))
   :elements (or pkg.customElements (fs.root buf :custom-elements.json))
   :eslint (or pkg.eslintConfig
               (fs.root buf [:eslint.config.js
                             :eslint.config.mjs
                             :eslint.config.cjs
                             :eslint.config.ts
                             :eslint.config.mts
                             :eslint.config.cts
                             :.eslintrc
                             :.eslintrc.js
                             :.eslintrc.cjs
                             :.eslintrc.json
                             :.eslintrc.yaml
                             :.eslintrc.yml]))
   :runner (if (uses :vitest) :vitest
               (uses :jest) :jest
               (uses "@web/test-runner") :web-test-runner)})

(fn M.lit-source? [buf]
  (: (vim.iter (vim.api.nvim_buf_get_lines buf 0 -1 false)) :any
     #(or ($1:find "from%s*['\"]lit[/'\"%-]") ($1:find :LitElement))))

(fn M.elements-root [buf attach]
  (local project (M.project buf))
  (when (or (= (. vim.bo buf :filetype) :html) project.lit project.elements
            (M.lit-source? buf))
    (attach (or (fs.root buf [:tsconfig.json
                              :jsconfig.json
                              :package.json
                              :.git]) project.root))))

;; Prefer nearby scripts/configs over dependency hints (tools can be
;; installed just for linting). Never execute the project's format script.
(local configs {:oxfmt [:.oxfmtrc.json
                        :.oxfmtrc.jsonc
                        :oxfmt.config.ts
                        :oxfmt.config.mts]
                :biome [:biome.json :biome.jsonc :.biome.json :.biome.jsonc]
                :dprint [:dprint.json
                         :dprint.jsonc
                         :.dprint.json
                         :.dprint.jsonc]
                :prettier [:.prettierrc
                           :.prettierrc.json
                           :.prettierrc.json5
                           :.prettierrc.yml
                           :.prettierrc.yaml
                           :.prettierrc.toml]})

(each [_ ext (ipairs [:js :cjs :mjs :ts :cts :mts])]
  (table.insert configs.prettier (.. ".prettierrc." ext))
  (table.insert configs.prettier (.. "prettier.config." ext)))

(fn configured? [dir files]
  (: (vim.iter files) :any #(vim.uv.fs_stat (fs.joinpath dir $1))))

(fn M.formatter [buf]
  (local ft (. vim.bo buf :filetype))
  (local biome? (vim.tbl_contains [:javascript
                                   :javascriptreact
                                   :typescript
                                   :typescriptreact
                                   :json
                                   :jsonc
                                   :css] ft))
  (var selected nil)
  (var dependency nil)
  (each [dir (fs.parents (vim.api.nvim_buf_get_name buf)) &until selected]
    (local pkg (or (manifest dir) {}))
    (local script (or (?. pkg :scripts :format) (?. pkg :scripts :fmt) ""))

    (fn uses [name]
      (or (?. pkg :devDependencies name) (?. pkg :dependencies name)))

    (set selected
         (if (script:match "%f[%w]oxfmt%f[%W]") :oxfmt
             (script:match "%f[%w]prettier%f[%W]") :prettier
             (and biome? (script:match "biome%s+format")) :biome
             (script:match "dprint%s+fmt") :dprint
             (configured? dir configs.oxfmt) :oxfmt
             (or pkg.prettier (configured? dir configs.prettier)) :prettier
             (and biome? (configured? dir configs.biome)) :biome
             (configured? dir configs.dprint) :dprint))
    (set dependency
         (or dependency
             (if (uses :oxfmt) :oxfmt
                 (uses :prettier) :prettier
                 (and biome? (uses "@biomejs/biome")) :biome)))
    (when (and (not selected) (vim.uv.fs_stat (fs.joinpath dir :.git)))
      (set selected (or dependency :prettier))))
  (or selected dependency :prettier))

(fn M.oxlint-root [buf]
  (or (fs.root buf [:.oxlintrc.json
                    :.oxlintrc.jsonc
                    :oxlint.config.ts
                    :oxlint.config.mts])
      (let [root (M.package-root buf)
            pkg (manifest root)]
        (when (or (?. pkg :devDependencies :oxlint)
                  (?. pkg :dependencies :oxlint))
          root))))

(fn M.info []
  (local p (M.project 0))
  (local formatter (M.formatter 0))
  (local lines [(or p.name "JS/TS")
                p.root
                (.. "Workspace: " (or (fs.root 0
                                               [:pnpm-workspace.yaml
                                                :yarn.lock
                                                :package-lock.json
                                                :pnpm-lock.yaml
                                                :.git])
                                      p.root))
                (.. "Tooling: " p.manager (if p.react " React" "")
                    (if p.lit " Lit" "") (if p.runner (.. " " p.runner) ""))
                (.. "LSP: " (table.concat (vim.tbl_map #(. $1 :name)
                                                       (vim.lsp.get_clients {:bufnr 0}))
                                          ", "))])
  (table.insert lines
                (.. "Formatter: " formatter " ("
                    (or (M.bin 0 formatter) "not installed") ")"))
  (when (M.oxlint-root 0)
    (table.insert lines (.. "oxlint: " (or (M.bin 0 :oxlint) "not installed"))))
  (each [_ name (ipairs [:eslint :lit-analyzer])]
    (table.insert lines (.. name ": " (or (M.bin 0 name) "not found"))))
  (vim.notify (table.concat lines "\n")))

M
