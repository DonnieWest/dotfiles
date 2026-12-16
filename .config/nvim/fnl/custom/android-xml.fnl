;; In-process language server for Android XML: completion and hover for layouts,
;; manifests, values, menus and drawables. There are no schema files; everything
;; is read from what the project already builds against:
;; - the SDK platform: attrs.xml, attrs_manifest.xml, widgets.txt, android.jar
;; - libraries (AppCompat, Material, ...): the AAR resources listed in AGP's
;;   merger.xml, so build the module once (./gradlew assembleDebug) to get them
;; - the module's own src/*/res
;; The index is cached per module and rebuilt after saving a resource file.

(local android-ns "http://schemas.android.com/apk/res/android")
(local auto-ns "http://schemas.android.com/apk/res-auto")
(local tools-ns "http://schemas.android.com/tools")

(fn read-file [path]
  (let [f (io.open path :r)]
    (when f
      (let [text (f:read :*a)]
        (f:close)
        text))))

(fn run [cmd]
  (let [res (: (vim.system cmd {:text true}) :wait 20000)]
    (or res.stdout "")))

(fn xml-attr [attrs key]
  (and attrs (attrs:match (.. "%f[%w_:]" key "%s*=%s*\"([^\"]*)\""))))

;;; Tokenizer ------------------------------------------------------------------

;; Walk the tags and comments of `text`, tolerating incomplete documents.
;; Calls (on-comment body) and (on-tag name attrs closing? self-closing? pos).
;; Returns the position and contents of a trailing unterminated tag or comment.
(fn scan [text on-tag ?on-comment]
  (var pos 1)
  (var open nil)
  (while (and pos (not open))
    (let [start (text:find "<" pos true)]
      (if (not start)
          (set pos nil)
          (= (text:sub start (+ start 3)) "<!--")
          (let [stop (text:find "-->" (+ start 4) true)]
            (if stop
                (do
                  (when ?on-comment (?on-comment (text:sub (+ start 4) (- stop 1))))
                  (set pos (+ stop 3)))
                (set open {: start :comment true})))
          (let [(_ name-end closing name) (text:find "^<(/?)([%w_.:%-?!]*)" start)]
            (var i (+ name-end 1))
            (var stop nil)
            ;; find the closing ">", skipping quoted attribute values
            (while (and i (not stop))
              (let [j (text:find "[\"'<>]" i)
                    c (and j (text:sub j j))]
                (if (= c ">") (set stop j)
                    (or (= c "\"") (= c "'"))
                    (let [q (text:find c (+ j 1) true)]
                      (set i (and q (+ q 1))))
                    (= c "<") (do
                                (set stop (- j 1))
                                (set i nil))
                    (set i nil))))
            (if stop
                (let [attrs (text:sub (+ name-end 1) (- stop 1))]
                  (on-tag name attrs (= closing "/")
                          (not= nil (attrs:find "/%s*$")) start)
                  (set pos (+ stop 1)))
                (set open {: start
                           : name
                           :closing (= closing "/")
                           :rest (text:sub (+ name-end 1))}))))))
  open)

;;; Resource index -------------------------------------------------------------

(local resource-tags {:string :string
                      :color :color
                      :dimen :dimen
                      :bool :bool
                      :integer :integer
                      :style :style
                      :drawable :drawable
                      :string-array :array
                      :integer-array :array
                      :array :array
                      :plurals :plurals})

(fn add-resource [index kind name]
  (when (not (. index.resources kind))
    (tset index.resources kind {}))
  (tset index.resources kind name true))

(fn add-attr [index name ns attrs doc]
  (let [key (.. ns " " name)
        def (or (. index.attrs key) {: name : ns :values [] :formats {}})
        format (xml-attr attrs :format)]
    (when format
      (each [f (format:gmatch "[%w_]+")]
        (tset def.formats f true)))
    (when (and doc (not def.doc))
      (set def.doc doc))
    (tset index.attrs key def)
    def))

;; Parse one values XML file: attribute definitions, styleables and resources.
;; `ns` is the namespace of unprefixed attributes declared in this file.
(fn index-values [index path ns]
  (var doc nil)
  (var styleable nil)
  (var attr nil)
  (scan (or (read-file path) "")
        (fn [tag attrs closing self-closing]
          (let [name (xml-attr attrs :name)]
            (if closing
                (if (= tag :declare-styleable) (set styleable nil)
                    (= tag :attr) (set attr nil))
                (= tag :declare-styleable)
                (when name
                  (set styleable (or (. index.styleables name) {:attrs {}}))
                  (set styleable.parent
                       (or (xml-attr attrs :parent) styleable.parent))
                  (tset index.styleables name styleable))
                (and (= tag :attr) name)
                (let [(prefix local-name) (name:match "^(android):(.+)$")
                      def (add-attr index (or local-name name)
                                    (if prefix android-ns ns) attrs doc)]
                  (when styleable
                    (tset styleable.attrs (.. def.ns " " def.name) true))
                  (when (not self-closing) (set attr def)))
                (and attr (or (= tag :enum) (= tag :flag)) name)
                (do
                  (tset attr.formats tag true)
                  (when (not (vim.tbl_contains attr.values name))
                    (table.insert attr.values name)))
                (and name (. resource-tags tag))
                (add-resource index (. resource-tags tag) name)
                (and name (= tag :item) (xml-attr attrs :type))
                (add-resource index (xml-attr attrs :type) name))
            (set doc nil)))
        (fn [body]
          (set doc (vim.trim (pick-values 1 (body:gsub "%s+" " ")))))))

(fn index-res-dir [index dir ns]
  (each [entry kind (vim.fs.dir dir)]
    (let [folder (.. dir "/" entry)
          base (entry:match "^[^-]+")]
      (when (= kind :directory)
        (if (= base :values)
            ;; translations and density variants only repeat names
            (when (= entry :values)
              (each [file (vim.fs.dir folder)]
                (when (file:match "%.xml$")
                  (index-values index (.. folder "/" file) ns))))
            (each [file (vim.fs.dir folder)]
              (let [name (file:match "^([%w_]+)")
                    path (.. folder "/" file)]
                (when name (add-resource index base name))
                (when (and (file:match "%.xml$")
                           (or (= base :layout) (= base :menu)
                               (= base :navigation)))
                  (each [id (: (or (read-file path) "") :gmatch "@%+id/([%w_.]+)")]
                    (add-resource index :id id))))))))))

;; widgets.txt: "Wandroid.widget.Button android.widget.TextView ..." where the
;; prefix is W (widget), L (layout) or P (LayoutParams)
(fn index-widgets [index path]
  (each [line (: (or (read-file path) "") :gmatch "[^\n]+")]
    (let [kind (line:sub 1 1)
          chain (vim.split (line:sub 2) " " {:plain true})
          class (. chain 1)]
      (when (not= kind :P)
        (for [i 1 (- (length chain) 1)]
          (tset index.supers (. chain i) (. chain (+ i 1))))
        (tset index.views class {:layout (= kind :L)})))))

;; Fill in index.supers for library classes, following each up to the framework
(fn resolve-supers [index classes]
  (when (and (> (length index.jars) 0) (= (vim.fn.executable :javap) 1))
    (let [classpath (table.concat index.jars ":")
          seen {}]
      (var wanted classes)
      (var rounds 0)
      (while (and (> (length wanted) 0) (< rounds 8))
        (let [out (run (vim.list_extend [:javap :-cp classpath] wanted))
              next-wanted []]
          (each [line (: out :gmatch "[^\n]+")]
            (let [decl (line:gsub "%b<>" "")
                  class (decl:match "class ([%w_.$]+)")
                  super (decl:match " extends ([%w_.$]+)")]
              (when (and class super)
                (tset index.supers class super)
                (when (and (not (super:match "^android%."))
                           (not (super:match "^java%."))
                           (not (. index.supers super))
                           (not (. seen super)))
                  (tset seen super true)
                  (table.insert next-wanted super)))))
          (set wanted next-wanted)
          (set rounds (+ rounds 1)))))))

;; The nearest known view among a class's superclasses
(fn view-ancestor [index class]
  (var parent (. index.supers class))
  (var depth 0)
  (while (and parent (< depth 20) (not (. index.views parent)))
    (set parent (. index.supers parent))
    (set depth (+ depth 1)))
  (and parent (. index.views parent)))

(fn index-library-views [index]
  (when (and (> (length index.jars) 0) (= (vim.fn.executable :unzip) 1))
    (let [wanted []]
      (each [_ jar (ipairs index.jars)]
        (each [path (: (run [:unzip :-Z1 jar]) :gmatch "[^\n]+")]
          (let [class (path:match "^([%w_/]+)%.class$")
                simple (and class (class:match "([%w_]+)$"))]
            (when (and simple (. index.styleables simple))
              (table.insert wanted (pick-values 1 (class:gsub "/" ".")))))))
      (resolve-supers index wanted)
      ;; keep the classes that turned out to be views
      (each [class (pairs index.supers)]
        (when (not (class:match "^android%."))
          (let [ancestor (view-ancestor index class)]
            (when ancestor
              (tset index.views class {:layout ancestor.layout}))))))))

;;; Project classes ------------------------------------------------------------

(fn source-files [root]
  (let [files []
        skip {:build true :.gradle true :.git true :node_modules true}]
    (each [path kind (vim.fs.dir root {:depth 30
                                       :skip #(not (. skip (vim.fs.basename $)))})]
      (when (and (= kind :file) (or (path:match "%.kt$") (path:match "%.java$")))
        (let [source-set (: (.. "/" path) :match "/src/([^/]+)/")]
          (when (and source-set (not (: (source-set:lower) :find :test)))
            (table.insert files (.. root "/" path))))))
    files))

(fn children [node ?kind]
  (icollect [child (node:iter_children)]
    (when (and (child:named) (or (not ?kind) (= (child:type) ?kind))) child)))

(fn child [node kind]
  (. (children node kind) 1))

;; Top-level classes of a Kotlin or Java file, with their superclass as written
(fn parse-classes [text lang]
  (let [(ok parser) (pcall vim.treesitter.get_string_parser text lang)]
    (when ok
      (let [tree (: (. (parser:parse) 1) :root)
            source {:package nil :imports {} :wildcards [] :classes []}
            node-text (fn [node]
                        (and node
                             (pick-values 1
                                          (: (vim.treesitter.get_node_text node text)
                                             :gsub "%b<>" ""))))]
        (each [_ node (ipairs (children tree))]
          (let [kind (node:type)]
            (if (or (= kind :package_header) (= kind :package_declaration))
                (set source.package
                     (: (node-text node) :match "package%s+([%w_.]+)"))
                (or (= kind :import_list) (= kind :import_header)
                    (= kind :import_declaration))
                (each [line (: (node-text node) :gmatch "[^\n;]+")]
                  (let [path (line:match "import%s+([%w_.*]+)")
                        alias (line:match "%sas%s+([%w_]+)")]
                    (when path
                      (if (path:match "%.%*$")
                          (table.insert source.wildcards (path:sub 1 -2))
                          (tset source.imports
                                (or alias (path:match "([%w_]+)$"))
                                path)))))
                (= kind :class_declaration)
                (let [modifiers (or (node-text (child node :modifiers)) "")
                      abstract (or (modifiers:find "%f[%a]abstract%f[%A]")
                                   (modifiers:find "%f[%a]sealed%f[%A]"))]
                  (var name nil)
                  (var super nil)
                  (if (= lang :java)
                      (let [superclass (child node :superclass)]
                        (set name (node-text (. (node:field :name) 1)))
                        (set super
                             (and superclass
                                  (node-text (. (children superclass) 1)))))
                      (let [specifiers (children node :delegation_specifier)]
                        (set name (node-text (child node :type_identifier)))
                        ;; the one with a constructor call is the class; without
                        ;; a primary constructor it is conventionally first
                        (each [_ specifier (ipairs specifiers)]
                          (let [call (child specifier :constructor_invocation)]
                            (when call
                              (set super (node-text (child call :user_type))))))
                        (when (and (not super) (. specifiers 1))
                          (set super
                               (node-text (child (. specifiers 1) :user_type))))))
                  (when (and name super)
                    (table.insert source.classes {: name : super : abstract}))))))
        source))))

(fn index-project-views [index root]
  ;; forget what the previous scan added
  (each [class (pairs index.project)]
    (tset index.supers class nil)
    (tset index.views class nil))
  (set index.project {})
  (let [found {}
        unknown []]
    (each [_ path (ipairs (if root (source-files root) []))]
      (let [text (or (read-file path) "")
            source (and (text:find "class" 1 true)
                        (parse-classes text (if (path:match "%.kt$") :kotlin :java)))]
        (each [_ class (ipairs (if source source.classes []))]
          (let [qualify #(if source.package (.. source.package "." $) $)]
            (tset found (qualify class.name)
                  {: source : qualify :super class.super
                   :abstract class.abstract})))))
    (let [known? #(or (. found $) (. index.views $) (. index.supers $))]
      (each [name class (pairs found)]
        (let [written class.super
              (head rest) (written:match "^([%w_]+)(.*)$")
              imported (. class.source.imports head)
              local-name (class.qualify written)
              super (if imported (.. imported rest)
                        (known? local-name) local-name
                        (written:find "^%l[%w_]*%.") written
                        (or (accumulate [match* nil _ prefix (ipairs class.source.wildcards)
                                         &until match*]
                              (let [candidate (.. prefix written)]
                                (when (known? candidate) candidate)))
                            local-name))]
          (tset index.supers name super)
          (tset index.project name true)
          (when (not (known? super))
            (table.insert unknown super)))))
    (resolve-supers index unknown)
    ;; without the library jars (module not built), guess from names such as
    ;; AppCompatTextView or MaterialButton
    (each [_ class (ipairs unknown)]
      (when (not (. index.supers class))
        (let [simple (class:match "([%w_]+)$")
              framework (.. "android.widget."
                            (: (simple:gsub "^AppCompat" "") :gsub "^Material" ""))]
          (when (. index.views framework)
            (tset index.supers class framework)))))
    ;; repeat so that views extending other project views are found
    (var added true)
    (while added
      (set added false)
      (each [name class (pairs found)]
        (let [ancestor (and (not (. index.views name)) (view-ancestor index name))]
          (when ancestor
            (tset index.views name {:layout ancestor.layout
                                    :abstract class.abstract})
            (set added true)))))))

(fn sdk-dir [root]
  (let [props (and root (read-file (.. root :/local.properties)))]
    (or (and props (props:match "sdk%.dir%s*=%s*([^\n\r]+)"))
        vim.env.ANDROID_HOME
        vim.env.ANDROID_SDK_ROOT
        (vim.fs.normalize "~/Android/Sdk"))))

;; The module's compileSdk platform if installed, else the newest one
(fn platform-dir [sdk module]
  (var wanted nil)
  (each [_ file (ipairs [:build.gradle :build.gradle.kts]) &until wanted]
    (let [text (and module (read-file (.. module "/" file)))]
      (set wanted (and text (text:match "compileSdk%a*[%s=(]+(%d+)")))))
  (var best nil)
  (var best-version -1)
  (each [name (vim.fs.dir (.. sdk :/platforms))]
    (var version (tonumber (name:match "^android%-([%d.]+)$")))
    (let [dir (.. sdk :/platforms/ name)]
      (when (and version (vim.uv.fs_stat (.. dir :/data/res/values/attrs.xml)))
        (when (= (math.floor version) (tonumber wanted))
          (set version (+ version 1000)))
        (when (> version best-version)
          (set best dir)
          (set best-version version)))))
  best)

;; AAR resource dirs of the module's dependencies, from the last build
(fn library-res-dirs [module]
  (let [dirs []]
    (when module
      (let [merger (read-file (.. module
                                  :/build/intermediates/incremental/debug/mergeDebugResources/merger.xml))]
        (each [path (: (or merger "") :gmatch "<source path=\"([^\"]*)\"")]
          (when (and (not (vim.startswith path (.. module "/")))
                     (vim.uv.fs_stat path))
            (table.insert dirs path)))))
    dirs))

(local cache {})

(fn build-index [root module]
  (let [index {:attrs {}
               :styleables {}
               :resources {}
               :platform-resources {}
               :supers {}
               :views {"android.view.View" {}}
               :project {}
               :jars []}
        sdk (sdk-dir root)
        platform (platform-dir sdk module)]
    (when platform
      (let [data (.. platform :/data)]
        (each [_ file (ipairs [:attrs.xml :attrs_manifest.xml])]
          (index-values index (.. data :/res/values/ file) android-ns))
        (index-widgets index (.. data :/widgets.txt))
        (set index.data data)
        (set index.jar (.. platform :/android.jar))))
    (let [jars index.jars]
      (each [_ res (ipairs (library-res-dirs module))]
        (index-res-dir index res auto-ns)
        (let [jar (.. (vim.fs.dirname res) :/jars/classes.jar)]
          (when (vim.uv.fs_stat jar) (table.insert jars jar))))
      (when module
        (each [_ res (ipairs (vim.fn.glob (.. module :/src/*/res) true true))]
          (index-res-dir index res auto-ns)))
      (index-library-views index)
      (index-project-views index root))
    index))

(fn project-dirs [path]
  (let [root (vim.fs.root path [:settings.gradle.kts :settings.gradle :gradlew])
        module (vim.fs.root path [:build.gradle.kts :build.gradle])]
    (values root (or module root))))

(fn get-index [path]
  (let [(root module) (project-dirs path)
        key (or module "")]
    (if (not (. cache key))
        (tset cache key (build-index root module))
        (. cache key :stale)
        (let [index (. cache key)]
          (set index.stale false)
          (index-project-views index root)))
    (. cache key)))

;; android.R names (public framework resources) and Manifest.permission
(fn platform-names [index class]
  (when (not (. index.platform-resources class))
    (let [names []]
      (when (and index.jar (= (vim.fn.executable :javap) 1))
        (each [name (: (run [:javap :-constants :-cp index.jar class]) :gmatch
                       " static [^\n;=]- ([%w_]+)%s*[;=]")]
          (table.insert names name)))
      (tset index.platform-resources class names)))
  (. index.platform-resources class))

;;; Cursor context -------------------------------------------------------------

;; Where is the cursor (at the end of `before`)?
(fn context [before]
  (let [stack []
        open (scan before
                   (fn [name attrs closing self-closing]
                     (if closing (table.remove stack)
                         (not (or self-closing (name:match "^[?!]")))
                         (table.insert stack {: name : attrs}))))
        parent (. stack (length stack))]
    (if (and open open.comment) nil
        (not open) {:kind :text : stack : parent}
        open.closing {:kind :closing : parent :token (.. open.name open.rest)}
        (= open.rest "") {:kind :tag : stack : parent :token open.name}
        (let [tag {:name open.name :attrs open.rest}
              ctx {: stack : parent : tag}]
          (var i 1)
          (var done false)
          (while (not done)
            (let [(s e attr quote-char) (open.rest:find "([%w_.:%-]+)%s*=%s*([\"'])" i)]
              (if (not s)
                  (do
                    (set ctx.kind :attribute)
                    (set ctx.token (or (: (open.rest:sub i) :match "%s([%w_.:%-]*)$")
                                       nil))
                    (set done true))
                  (let [close (open.rest:find quote-char (+ e 1) true)]
                    (if close
                        (set i (+ close 1))
                        (do
                          (set ctx.kind :value)
                          (set ctx.attribute attr)
                          (set ctx.token (open.rest:sub (+ e 1)))
                          (set done true)))))))
          (when ctx.token ctx)))))

(fn namespaces [text]
  (let [by-prefix {}
        by-uri {}]
    (each [prefix uri (text:gmatch "xmlns:([%w_]+)%s*=%s*\"([^\"]*)\"")]
      (tset by-prefix prefix uri)
      (tset by-uri uri prefix))
    {: by-prefix : by-uri}))

(fn file-kind [path]
  (if (vim.endswith path :AndroidManifest.xml) :manifest
      (let [dir (vim.fs.basename (vim.fs.dirname path))]
        (dir:match "^[^-]+"))))

;;; Which tags and attributes apply -------------------------------------------

(fn simple-name [class]
  (class:match "([%w_]+)$"))

(local short-packages ["android.widget." "android.view." "android.webkit."
                       "android.app."])

(fn resolve-class [index tag]
  (if (= tag "") nil
      (tag:find "." 1 true) tag
      (accumulate [found nil _ prefix (ipairs short-packages) &until found]
        (let [class (.. prefix tag)]
          (when (. index.views class) class)))))

;; Styleable names along a view's class hierarchy, e.g. Button TextView View
(fn class-chain [index tag]
  (let [chain []]
    (var class (resolve-class index tag))
    (if (not class)
        (do
          ;; unknown (custom or unbuilt) view: at least offer View attributes
          (table.insert chain (simple-name tag))
          (table.insert chain :View))
        (while (and class (< (length chain) 20))
          (table.insert chain (simple-name class))
          (set class (. index.supers class))))
    (when (not (vim.tbl_contains chain :View))
      (table.insert chain :View))
    chain))

(local drawable-tags
       {:vector [:VectorDrawable]
        :group [:VectorDrawableGroup]
        :path [:VectorDrawablePath]
        :clip-path [:VectorDrawableClipPath]
        :shape [:GradientDrawable]
        :solid [:GradientDrawableSolid]
        :stroke [:GradientDrawableStroke]
        :corners [:DrawableCorners]
        :padding [:GradientDrawablePadding]
        :size [:GradientDrawableSize]
        :gradient [:GradientDrawableGradient]
        :selector [:StateListDrawable]
        :item [:StateListDrawableItem :LayerDrawableItem :DrawableStates]
        :layer-list [:LayerDrawable]
        :ripple [:RippleDrawable]
        :inset [:InsetDrawable]
        :bitmap [:BitmapDrawable]
        :rotate [:RotateDrawable]
        :scale [:ScaleDrawable]
        :clip [:ClipDrawable]
        :adaptive-icon []
        :background []
        :foreground []
        :monochrome []})

(local values-children
       {:resources [:string :color :dimen :style :string-array :integer-array
                    :plurals :bool :integer :item :attr :declare-styleable]
        :style [:item]
        :string-array [:item]
        :integer-array [:item]
        :plurals [:item]
        :declare-styleable [:attr]
        :attr [:enum :flag]})

(fn manifest-tag [styleable]
  (if (= styleable :AndroidManifest) :manifest
      (let [rest (styleable:match "^AndroidManifest(.+)$")]
        (when rest
          (pick-values 1 (: (: (rest:gsub "(%l)(%u)" "%1-%2") :lower) :gsub
                            "_" "-"))))))

(fn tag-styleables [index kind tag parent]
  (if (= kind :manifest)
      (icollect [name (pairs index.styleables)]
        (when (= (manifest-tag name) tag) name))
      (= kind :menu)
      (or (. {:menu [:Menu] :item [:MenuItem] :group [:MenuGroup]} tag) [])
      (or (= kind :drawable) (= kind :mipmap) (= kind :color))
      (or (. drawable-tags tag) [])
      (= kind :values) []
      ;; layouts, preference screens and anything else made of classes
      (let [names (class-chain index tag)]
        (when (and parent (= kind :layout))
          (each [_ class (ipairs (class-chain index parent))]
            (table.insert names (.. class :_Layout)))
          (table.insert names :ViewGroup_Layout)
          (table.insert names :ViewGroup_MarginLayout))
        names)))

(fn tag-names [index kind parent]
  (if (= kind :manifest)
      (icollect [name styleable (pairs index.styleables)]
        (let [tag (manifest-tag name)
              parents (or styleable.parent :AndroidManifest)]
          (when (and tag (if parent
                             (accumulate [found false p (parents:gmatch "%S+") &until found]
                               (= (manifest-tag p) parent))
                             (= tag :manifest)))
            tag)))
      (= kind :values) (or (. values-children (or parent "")) [:resources])
      (= kind :menu) [:menu :item :group]
      (or (= kind :drawable) (= kind :mipmap) (= kind :color))
      (icollect [name (pairs drawable-tags)] name)
      (let [names (icollect [class view (pairs index.views)]
                    (if view.abstract nil (accumulate [short false _ prefix (ipairs short-packages)
                                     &until short]
                          (vim.startswith class prefix))
                        (simple-name class)
                        class))]
        (vim.list_extend names [:include :merge :requestFocus :view])
        names)))

(fn tag-attrs [index kind tag parent]
  (let [result {}]
    (each [_ name (ipairs (tag-styleables index kind tag parent))]
      (let [styleable (. index.styleables name)]
        (when styleable
          (each [key (pairs styleable.attrs)]
            (tset result key (. index.attrs key))))))
    result))

;;; Completion -----------------------------------------------------------------

(local kinds vim.lsp.protocol.CompletionItemKind)

(fn attr-doc [def]
  (let [formats (vim.tbl_keys def.formats)]
    (table.sort formats)
    (.. (if (> (length formats) 0)
            (.. "*" (table.concat formats " | ") "*\n\n")
            "")
        (or def.doc "")
        (if (> (length def.values) 0)
            (.. "\n\nValues: `" (table.concat def.values "`, `") "`")
            ""))))

(fn qualified [ns def]
  (let [prefix (. ns.by-uri def.ns)]
    (and prefix (.. prefix ":" def.name))))

(fn attribute-items [index kind ctx ns]
  (let [items []
        tag ctx.tag.name
        parent (and ctx.parent ctx.parent.name)
        present {}
        add (fn [label snippet ?def ?sort]
              (when (not (. present label))
                (tset present label true)
                (table.insert items
                              {: label
                               :kind kinds.Property
                               :insertText snippet
                               :insertTextFormat 2
                               :sortText (.. (or ?sort :5) label)
                               :documentation (and ?def
                                                   {:kind :markdown
                                                    :value (attr-doc ?def)})})))]
    (each [name (ctx.tag.attrs:gmatch "([%w_.:%-]+)%s*=")]
      (tset present name true))
    (each [_ def (pairs (tag-attrs index kind tag parent))]
      (let [name (qualified ns def)]
        (when name
          (add name (.. name "=\"$1\"") def
               (if (or (= def.name :layout_width) (= def.name :layout_height))
                   :1
                   (def.name:match "^layout_") :3
                   :2)))))
    (when (= kind :layout)
      (let [android (. ns.by-uri android-ns)]
        (when android
          (let [id (.. android ":id")]
            (add id (.. id "=\"@+id/$1\"") (. index.attrs (.. android-ns " id"))
                 :1))))
      (when (= tag :include) (add :layout "layout=\"@layout/$1\"" nil :1))
      (add :style "style=\"$1\""))
    (when (and (= kind :values) (or (= tag :item) (. resource-tags tag)
                                    (= tag :attr) (= tag :declare-styleable)))
      (add :name "name=\"$1\"" nil :1)
      (when (= tag :style) (add :parent "parent=\"$1\"")))
    (when (not ctx.parent)
      (each [_ [prefix uri] (ipairs [[:android android-ns] [:app auto-ns]
                                     [:tools tools-ns]])]
        (when (not (. ns.by-uri uri))
          (add (.. "xmlns:" prefix) (.. "xmlns:" prefix "=\"" uri "\"") nil :8))))
    ;; tools: attributes override android:/app: ones in the preview only
    (let [tools (. ns.by-uri tools-ns)]
      (when (and tools ctx.token (vim.startswith ctx.token (.. tools ":")))
        (each [_ name (ipairs [:context :ignore :targetApi :listitem :showIn])]
          (add (.. tools ":" name) (.. tools ":" name "=\"$1\"")))
        (each [_ def (pairs (tag-attrs index kind tag parent))]
          (add (.. tools ":" def.name) (.. tools ":" def.name "=\"$1\"") def))))
    items))

(local reference-kinds {:string [:string]
                        :color [:color]
                        :dimension [:dimen]
                        :boolean [:bool]
                        :integer [:integer]
                        :reference [:string :color :dimen :drawable :mipmap
                                    :layout :style :id :array :anim :font :xml
                                    :menu :raw]})

;; Narrow "reference" attributes by their name
(fn reference-types [name]
  (let [lower (name:lower)]
    (if (= name :id) [:id]
        (name:match "^layout_") [:id]
        (lower:match "background") [:drawable :color :mipmap]
        (or (lower:match "src") (lower:match "drawable") (lower:match "icon"))
        [:drawable :mipmap :color]
        (lower:match "style") [:style]
        (lower:match "theme") [:style]
        (lower:match "layout") [:layout]
        (lower:match "font") [:font]
        (lower:match "anim") [:anim :animator]
        reference-kinds.reference)))

(fn value-items [index def token]
  (let [items []
        seen {}
        add (fn [label kind ?sort]
              (when (not (. seen label))
                (tset seen label true)
                (table.insert items {: label : kind :sortText (.. (or ?sort :5) label)})))]
    (each [_ value (ipairs def.values)]
      (add value kinds.EnumMember :1))
    (when def.formats.boolean
      (add :true kinds.Value :1)
      (add :false kinds.Value :1))
    (when (= def.name :id) (add "@+id/" kinds.Reference :1))
    (let [types {}]
      (each [format (pairs def.formats)]
        (when (not= format :reference)
          (each [_ t (ipairs (or (. reference-kinds format) []))]
            (tset types t true))))
      ;; a bare "reference" says nothing about the type, so go by the name
      (when (and def.formats.reference (not (next types)))
        (each [_ t (ipairs (reference-types def.name))]
          (tset types t true)))
      (each [kind (pairs types)]
        (each [name (pairs (or (. index.resources kind) {}))]
          (add (.. "@" kind "/" name) kinds.Reference :3)))
      ;; framework resources are numerous: only once "@android:" is typed
      (when (token:match "^@android:")
        (each [kind (pairs types)]
          (each [_ name (ipairs (platform-names index (.. "android.R$" kind)))]
            (add (.. "@android:" kind "/" (name:gsub "_" (if (= kind :style) "." "_")))
                 kinds.Reference))))
      (when (and (next types) (token:match "^%?"))
        (each [_ d (pairs index.attrs)]
          (add (.. (if (= d.ns android-ns) "?android:attr/" "?attr/") d.name)
               kinds.Reference))))
    items))

(fn manifest-name-values [index tag]
  (if (= tag :uses-permission)
      (icollect [_ name (ipairs (platform-names index "android.Manifest$permission"))]
        (.. "android.permission." name))
      (or (= tag :action) (= tag :category))
      (let [names []]
        (each [_ file (ipairs (if (= tag :category) [:categories.txt]
                                  [:activity_actions.txt :broadcast_actions.txt
                                   :service_actions.txt]))]
          (each [line (: (or (read-file (.. (or index.data "") "/" file)) "")
                         :gmatch "[^\r\n]+")]
            (table.insert names line)))
        names)
      []))

(fn attribute-def [index kind ctx ns]
  (let [(prefix name) (ctx.attribute:match "^([%w_]+):(.+)$")
        uri (and prefix (. ns.by-prefix prefix))]
    (if (= uri tools-ns)
        (or (. index.attrs (.. android-ns " " name))
            (. index.attrs (.. auto-ns " " name)))
        uri
        (. index.attrs (.. uri " " name)))))

(fn completion-items [index kind ctx ns]
  (let [label-items (fn [labels item-kind]
                      (icollect [_ label (ipairs labels)]
                        {: label :kind item-kind}))
        parent (and ctx.parent ctx.parent.name)]
    (if (= ctx.kind :tag)
        (label-items (tag-names index kind parent) kinds.Class)
        (= ctx.kind :closing)
        (if parent [{:label parent :kind kinds.Class :insertText (.. parent ">")}] [])
        (= ctx.kind :attribute)
        (attribute-items index kind ctx ns)
        (= ctx.kind :value)
        (let [def (attribute-def index kind ctx ns)]
          (if (and (= kind :manifest) (: ctx.attribute :match ":name$"))
              (label-items (manifest-name-values index ctx.tag.name) kinds.Constant)
              (and (= kind :values) (= ctx.attribute :name) (= ctx.tag.name :item)
                   (= parent :style))
              (label-items (icollect [_ d (pairs index.attrs)]
                             (if (= d.ns android-ns) (.. "android:" d.name) d.name))
                           kinds.Property)
              (= ctx.attribute :style)
              (value-items index {:name :style :values [] :formats {:reference true}}
                           ctx.token)
              (and (= kind :values) (= ctx.attribute :parent))
              (label-items (vim.tbl_keys (or index.resources.style {}))
                           kinds.Reference)
              (= ctx.attribute :layout)
              (value-items index {:name :layout :values [] :formats {:reference true}}
                           ctx.token)
              def
              (value-items index def ctx.token)
              []))
        ;; text of <item name="android:attr"> inside a style
        (and (= ctx.kind :text) (= kind :values) (= parent :item))
        (let [name (xml-attr ctx.parent.attrs :name)
              (prefix local-name) (: (or name "") :match "^(android):(.+)$")
              def (and name
                       (. index.attrs (.. (if prefix android-ns auto-ns) " "
                                          (or local-name name))))]
          (set ctx.token (or (: (or ctx.text "") :match "[^>%s|]*$") ""))
          (if def (value-items index def ctx.token) []))
        [])))

;;; LSP ------------------------------------------------------------------------

(fn buffer-for [uri]
  (vim.uri_to_bufnr uri))

(fn completion [params]
  (let [bufnr (buffer-for params.textDocument.uri)
        path (vim.api.nvim_buf_get_name bufnr)
        row params.position.line
        line (or (. (vim.api.nvim_buf_get_lines bufnr row (+ row 1) false) 1) "")
        col (vim.str_byteindex line :utf-16 params.position.character false)
        lines (vim.api.nvim_buf_get_lines bufnr 0 row false)
        _ (table.insert lines (line:sub 1 col))
        before (table.concat lines "\n")
        ctx (context before)]
    (if (not ctx)
        {:isIncomplete false :items []}
        (let [text (table.concat (vim.api.nvim_buf_get_lines bufnr 0 -1 false) "\n")
              index (get-index path)]
          (set ctx.text before)
          (let [items (completion-items index (file-kind path) ctx
                                        (namespaces text))
                token (or ctx.token "")
                ;; flags: only replace the part after the last "|"
                token (if (= ctx.kind :value) (token:match "[^|]*$") token)
                range {:start {:line row
                               :character (- params.position.character
                                             (vim.str_utfindex token :utf-16))}
                       :end params.position}]
            (each [_ item (ipairs items)]
              (set item.textEdit {: range :newText (or item.insertText item.label)})
              (set item.insertText nil))
            ;; "@android:" switches to the framework resources
            {:isIncomplete (= ctx.kind :value) : items})))))

(fn hover [params]
  (let [bufnr (buffer-for params.textDocument.uri)
        path (vim.api.nvim_buf_get_name bufnr)
        row params.position.line
        line (or (. (vim.api.nvim_buf_get_lines bufnr row (+ row 1) false) 1) "")
        col (+ 1 (vim.str_byteindex line :utf-16 params.position.character false))
        text (table.concat (vim.api.nvim_buf_get_lines bufnr 0 -1 false) "\n")
        ns (namespaces text)]
    (var result nil)
    (var from 1)
    (while (and from (not result))
      (let [(s e prefix name) (line:find "([%w_]+):([%w_]+)" from)]
        (when (and s (<= s col e))
          (let [uri (. ns.by-prefix prefix)
                index (get-index path)
                def (. index.attrs (.. (if (= uri tools-ns) android-ns (or uri ""))
                                       " " name))]
            (when def
              (set result {:contents {:kind :markdown
                                      :value (.. "**" prefix ":" name "**\n\n"
                                                 (attr-doc def))}}))))
        (set from (and e (+ e 1)))))
    result))

(local handlers
       {:initialize (fn []
                      {:capabilities {:completionProvider {:triggerCharacters ["<" ":" " " "\""
                                                                               "@" "/" "|" "?"]}
                                      :hoverProvider true
                                      :textDocumentSync {:openClose true :change 1 :save true}}
                       :serverInfo {:name :android_xml}})
        :textDocument/completion completion
        :textDocument/hover hover
        :shutdown (fn [] nil)})

(fn server [dispatchers]
  (var closing false)
  (var id 0)
  {:request (fn [method params callback]
              (set id (+ id 1))
              (let [handler (. handlers method)]
                (vim.schedule (fn []
                                (if (not handler)
                                    (callback {:code -32601 :message "Method not found"})
                                    (let [(ok result) (pcall handler params)]
                                      (if ok
                                          (callback nil result)
                                          (callback {:code -32603
                                                     :message (tostring result)})))))))
              (values true id))
   :notify (fn [method]
             (if (= method :textDocument/didSave)
                 (each [key (pairs cache)] (tset cache key nil))
                 (= method :exit)
                 (dispatchers.on_exit 0 0))
             true)
   :is_closing (fn [] closing)
   :terminate (fn [] (set closing true))})

;; Rescan project views after a source file is saved
(vim.api.nvim_create_autocmd :BufWritePost
                             {:group (vim.api.nvim_create_augroup :custom_android_xml {})
                              :pattern [:*.kt :*.java]
                              :callback #(each [_ index (pairs cache)]
                                           (set index.stale true))})

;; Attach only to Android resource files and manifests inside a Gradle project
(fn root-dir [bufnr on-dir]
  (let [path (vim.api.nvim_buf_get_name bufnr)]
    (when (or (path:find "/res/[%w%-+]+/[^/]+%.xml$")
              (vim.endswith path :/AndroidManifest.xml))
      (let [(root) (project-dirs path)]
        (when root (on-dir root))))))

{:cmd server :filetypes [:xml] :root_dir root-dir}
