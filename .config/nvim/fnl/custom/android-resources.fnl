;; Which resources a build has. Adding or removing one needs a restart
;; (developer.android.com/studio/run, "Code changes that require app restart"),
;; and Google's deploy agent can take the app down trying. So the names in the
;; APK are compared with those of the last build put on the device.

(local M {})

;; The newest aapt2 of the SDK the project at `dir` builds with
(fn aapt2 [dir]
  (let [root (vim.fs.root dir :local.properties)
        props (and root (vim.fn.readfile (.. root :/local.properties)))
        sdk (or (and props
                     (: (table.concat props "\n") :match
                        "sdk%.dir%s*=%s*([^\n\r]+)"))
                vim.env.ANDROID_HOME vim.env.ANDROID_SDK_ROOT
                (vim.fs.normalize "~/Android/Sdk"))
        tools (vim.fn.glob (.. sdk :/build-tools/*/aapt2) false true)]
    (table.sort tools #(< (vim.version.cmp (: $1 :match "build%-tools/([^/]+)")
                                           (: $2 :match "build%-tools/([^/]+)"))
                          0))
    (. tools (length tools))))

;; Call `done` with the type/name of each resource in `apk`, or nil if unknown
(fn M.names [dir apk done]
  (let [(ok tool) (pcall aapt2 dir)]
    (if (not (and ok tool))
        (done nil)
        (vim.system [tool :dump :resources apk] {:text true :timeout 20000}
                    (vim.schedule_wrap (fn [res]
                                         (let [names (icollect [name (: (or res.stdout
                                                                           "")
                                                                        :gmatch
                                                                        "resource 0x%x+ ([^%s]+)")]
                                                       name)]
                                           (done (when (and (= res.code 0)
                                                            (> (length names) 0))
                                                   names)))))))))

(fn record [serial pkg]
  (.. (vim.fn.stdpath :state) :/android-deploy/resources- (serial:gsub "[^%w]" "_")
      "-" pkg))

;; `names` are now what's on the device (nil: unknown)
(fn M.save [serial pkg names]
  (let [file (record serial pkg)]
    (if names
        (do
          (vim.fn.mkdir (vim.fs.dirname file) :p)
          (vim.fn.writefile names file))
        (vim.fn.delete file))))

;; A resource in `names` or on the device but not both, or nil
(fn M.changed [serial pkg names]
  (let [file (record serial pkg)]
    (when (and names (= (vim.fn.filereadable file) 1))
      (let [old (collect [_ name (ipairs (vim.fn.readfile file))]
                  (values name true))
            new (collect [_ name (ipairs names)]
                  (values name true))]
        (or (accumulate [found nil _ name (ipairs names) &until found]
              (when (not (. old name)) name))
            (accumulate [found nil name (pairs old) &until found]
              (when (not (. new name)) name)))))))

M
