;; Which device and build variant a project uses, remembered per project root in
;; stdpath("state")/android-projects.json.

(local M {})

(fn store-path []
  (vim.fs.joinpath (vim.fn.stdpath :state) :android-projects.json))

(fn load []
  (let [path (store-path)]
    (if (vim.uv.fs_stat path)
        (let [(ok data) (pcall vim.json.decode
                               (table.concat (vim.fn.readfile path) "\n"))]
          (if ok data {}))
        {})))

(fn M.get [root key]
  (?. (load) root key))

(fn M.set [root key value]
  (let [data (load)
        entry (or (. data root) {})]
    (tset entry key value)
    (tset data root entry)
    (vim.fn.mkdir (vim.fn.stdpath :state) :p)
    (vim.fn.writefile [(vim.json.encode data)] (store-path))))

;; Usable devices and emulators (not offline or unauthorized ones)
(fn M.connected []
  (if (not= (vim.fn.executable :adb) 1)
      []
      (icollect [_ line (ipairs (vim.fn.systemlist [:adb :devices :-l]))]
        (let [(serial details) (line:match "^(%S+)%s+device%s*(.*)$")]
          (when serial
            {: serial :model (details:match "model:(%S+)")})))))

(fn describe [device]
  (.. device.serial (if device.model (.. "  " device.model) "")))

;; The device to use without asking: the remembered one, else the only one
(fn M.current [root]
  (let [devices (M.connected)
        saved (M.get root :device)]
    (or (accumulate [found nil _ d (ipairs devices)]
          (or found (and (= d.serial saved) saved)))
        (and (= (length devices) 1) (. devices 1 :serial)))))

;; `?cancel` runs when there is no device or the user picks none
(fn M.choose [root f ?cancel]
  (let [devices (M.connected)]
    (if (= (length devices) 0)
        (do
          (vim.notify "No device or emulator connected (:AndroidEmulator starts one)"
                      vim.log.levels.ERROR {:title :Android})
          (when ?cancel (?cancel)))
        (vim.ui.select devices
                       {:prompt "Device for this project:" :format_item describe}
                       (fn [choice]
                         (if choice
                             (do
                               (M.set root :device choice.serial)
                               (when f (f choice.serial)))
                             (when ?cancel (?cancel))))))))

;; Call `f` with a serial, asking only when the choice is ambiguous
(fn M.with-device [root f ?cancel]
  (let [serial (M.current root)]
    (if serial (f serial) (M.choose root f ?cancel))))

M
