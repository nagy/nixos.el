;;; nixos-test.el --- Tests for nixos -*- lexical-binding: t -*-

;; Copyright (C) 2026  Daniel Nagy

;; This file is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.

;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU Affero General Public License for more details.

;; You should have received a copy of the GNU Affero General Public
;; License along with this file.  If not, see
;; <https://www.gnu.org/licenses/>.

;; To run these tests:
;;
;;   (require 'nixos)
;;   (require 'ert)
;;
;; Then: M-x ert RET nixos

;;; Code:

(require 'nixos)
(require 'ol-nixos)
(require 'ert)
(require 'cl-lib)
;; The `ol-nixos' exporters escape a generated link text with the
;; transcoder of the backend that runs them, which Org loads on demand.
(require 'ox-html)
(require 'ox-latex)

(declare-function display-buffer-other-window "window")

(ert-deftest nixos-loads-nix-mode ()
  "Loading `nixos' makes the nix executable variables available."
  (should (featurep 'nix-mode))
  (should (boundp 'nix-instantiate-executable))
  (should (boundp 'nix-executable)))


;;; Helpers

(cl-defun nixos-test--options-hash (&rest entries)
  "Build a hash table of mock NixOS options or Nix packages.
ENTRIES are (KEY . PLIST) pairs where PLIST is a flat plist
containing at least :description.  Keyword keys (:foo) are
converted to strings by stripping the leading colon."
  (let ((table (make-hash-table :test 'equal)))
    (dolist (e entries table)
      (let ((inner (make-hash-table :test 'equal)))
        (cl-loop for (prop val) on (cdr e) by #'cddr
                 do (puthash (substring (symbol-name prop) 1) val inner))
        (puthash (car e) inner table)))))

(defalias 'nixos-test--packages-hash #'nixos-test--options-hash)

(defun nixos-test--option-table (raw)
  "Return an option cache of `nixos-option' objects from RAW entries."
  (let ((table (make-hash-table :test 'equal)))
    (maphash (lambda (name data)
               (puthash name (nixos-option-from-json name data) table))
             raw)
    table))

(defun nixos-test--package-table (raw)
  "Return a package cache of `nixos-package' objects from RAW entries."
  (let ((table (make-hash-table :test 'equal)))
    (maphash (lambda (key data)
               (let ((name (if (string-match nixos--package-output-re key)
                               (substring key (match-end 0))
                             key)))
                 (puthash name (nixos-package-from-search name data)
                          table)))
             raw)
    table))

(defun nixos-test--flake-package-json (&rest pairs)
  "Return the parsed flake package JSON built from PAIRS.
PAIRS alternate a package name and its store path, where a nil path
marks a package that failed to evaluate."
  (let ((table (make-hash-table :test 'equal)))
    (cl-loop for (name path) on pairs by #'cddr
             do (puthash name
                         (let ((inner (make-hash-table :test 'equal)))
                           (if path
                               (puthash "path" path inner)
                             (puthash "failed" t inner))
                           inner)
                         table))
    table))

(defmacro nixos-test--with-options (options &rest body)
  "Bind OPTIONS as a `nixos-option' cache while BODY runs."
  (declare (indent 1))
  `(let ((nixos--options-cache (nixos-test--option-table ,options)))
     ,@body))

(defmacro nixos-test--with-packages (packages &rest body)
  "Bind PACKAGES as a `nixos-package' cache while BODY runs.
BODY sees `nixos--packages-cache' and `nixos--packages-keys'
bound from PACKAGES."
  (declare (indent 1))
  `(let* ((nixos--packages-cache (nixos-test--package-table ,packages))
          (nixos--package-key-prefix "legacyPackages.x86_64-linux.")
          (nixos--packages-keys
           (sort (hash-table-keys nixos--packages-cache) #'string<)))
     ,@body))


(defun nixos-test--package-details (info &optional name)
  "Return the detail map built from package INFO for NAME."
  (nixos--package-details
   (nixos-package-from-info (or name "htop") info)))

(defmacro nixos-test--with-rendered-option (option &rest body)
  "Render OPTION as an option detail buffer and run BODY there."
  (declare (indent 1))
  `(let ((option ,option))
     (with-temp-buffer
       (nixos-browse-mode)
       (nixos--browse-setup 'option (nixos-option-name option))
       (nixos--install-detail-row
        (nixos-detail-row-create
         :key (list 'option (nixos-option-name option))
         :object option))
       ,@body)))

;;; Unit tests

(ert-deftest nixos-option-from-json ()
  "`nixos-option-from-json' reads option fields and drops JSON null."
  (let ((data (make-hash-table :test 'equal)))
    (puthash "description" "A test option" data)
    (puthash "type" "boolean" data)
    (puthash "declarations" ["a.nix" "b.nix"] data)
    (puthash "default" :null data)
    (puthash "example" :null data)
    (let ((option (nixos-option-from-json "services.foo" data)))
      (should (nixos-option-p option))
      (should (equal (nixos-option-name option) "services.foo"))
      (should (equal (nixos-option-description option) "A test option"))
      (should (equal (nixos-option-type option) "boolean"))
      (should (equal (nixos-option-declarations option)
                     '("a.nix" "b.nix")))
      (should-not (nixos-option-default option))
      (should-not (nixos-option-example option)))))


;;; Annotation

(ert-deftest nixos-annotate ()
  "`nixos--annotate' right-aligns a description and drops an empty one."
  (let ((ann (nixos--annotate "A description")))
    (should (stringp ann))
    (should (string-match-p "A description" ann))
    (should (text-property-not-all 0 (length ann) 'display nil ann)))
  (should-not (nixos--annotate "")))


;;; Options collection & annotation

(ert-deftest nixos-option-annotate ()
  "Annotation for a NixOS option shows its description."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable"
         :description "Whether to enable foo."))
    (let ((ann (nixos--option-annotate "services.foo.enable")))
      (should (stringp ann))
      (should (string-match-p "Whether to enable foo" ann)))))

(ert-deftest nixos-option-annotate-missing-key ()
  "Annotation returns nil for a key not in the cache."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("foo" :description "bar"))
    (should-not (nixos--option-annotate "nonexistent"))))

(ert-deftest nixos-option-collection-metadata ()
  "The metadata action names the nixos-option category and annotator."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "foo"))
    (let* ((collection (nixos--option-collection))
           (table (list-collection-completion-table collection))
           (meta (funcall table "" nil 'metadata)))
      (should (consp meta))
      (should (eq (car meta) 'metadata))
      (should (eq (alist-get 'category (cdr meta)) 'nixos-option))
      (should (assq 'annotation-function (cdr meta))))))

(ert-deftest nixos-option-collection-completion ()
  "Completion action returns matching candidates."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "foo")
       '("services.bar.enable" :description "bar")
       '("system.stateVersion" :description "version"))
    (let* ((table (list-collection-completion-table
                   (nixos--option-collection)))
           (cands (funcall table "services" nil t)))
      (should (equal (sort (copy-sequence cands) #'string<)
                     '("services.bar.enable" "services.foo.enable"))))))

(ert-deftest nixos-option-collection-empty ()
  "Completion returns nil when no candidates match."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("foo" :description "bar"))
    (let ((table (list-collection-completion-table
                  (nixos--option-collection))))
      (should-not (funcall table "zzz" nil t)))))


;;; Package collection & annotation

(ert-deftest nixos-package-annotate ()
  "Annotation for a Nix package shows its description."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop"
         :description "Interactive process viewer"))
    (let ((ann (nixos--package-annotate "htop")))
      (should (stringp ann))
      (should (string-match-p "Interactive process viewer" ann)))))

(ert-deftest nixos-package-collection-keys ()
  "Package collection returns short names."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop")
       '("legacyPackages.x86_64-linux.neovim"
         :pname "neovim"))
    (let* ((table (list-collection-completion-table
                   (nixos--package-collection)))
           (cands (funcall table "" nil t)))
      (should (equal (sort (copy-sequence cands) #'string<)
                     '("htop" "neovim"))))))

(ert-deftest nixos-package-collection-filter ()
  "Package collection respects prefix filter."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.python3" :pname "python3")
       '("legacyPackages.x86_64-linux.python39" :pname "python39")
       '("legacyPackages.x86_64-linux.htop" :pname "htop"))
    (let* ((table (list-collection-completion-table
                   (nixos--package-collection)))
           (cands (funcall table "python" nil t)))
      (should (equal (sort (copy-sequence cands) #'string<)
                     '("python3" "python39"))))))


;;; Cache

(ert-deftest nixos-refresh-cache-clears-the-caches ()
  "`nixos-refresh-cache' resets every data cache."
  (setq nixos--options-cache (make-hash-table :test 'equal)
        nixos--package-meta-cache (make-hash-table :test 'equal)
        nixos--packages-cache (make-hash-table :test 'equal)
        nixos--package-key-prefix "legacyPackages.x86_64-linux."
        nixos--packages-keys '("a"))
  (nixos-refresh-cache)
  (should-not nixos--options-cache)
  (should-not nixos--package-meta-cache)
  (should-not nixos--packages-cache)
  (should-not nixos--package-key-prefix)
  (should-not nixos--packages-keys))

(ert-deftest nixos-refresh-cache-keeps-nixpkgs-root ()
  "`nixos-refresh-cache' keeps `nixos--nixpkgs-root' (immutable)."
  (setq nixos--nixpkgs-root "/nix/store/nixpkgs-source")
  (unwind-protect
      (progn
        (nixos-refresh-cache)
        (should (equal nixos--nixpkgs-root "/nix/store/nixpkgs-source")))
    (setq nixos--nixpkgs-root nil)))

(ert-deftest nixos-ensure-nixpkgs-root ()
  "`nixos--ensure-nixpkgs-root' discovers the nixpkgs root from NIX_PATH."
  (let ((nixos--nixpkgs-root nil))
    (let ((nix-instantiate-executable "nix-instantiate"))
      (cl-letf (((symbol-function 'call-process)
                 (lambda (_program &optional _infile destination _display &rest _args)
                   (when (eq destination t)
                     (insert "[{\"path\":\"/nix/store/nixpkgs-source\",\"prefix\":\"nixpkgs\"}]"))
                   0)))
        (should (equal (nixos--ensure-nixpkgs-root)
                       "/nix/store/nixpkgs-source"))
        ;; Second call uses cache, doesn't invoke call-process.
        (let ((called nil))
          (cl-letf (((symbol-function 'call-process)
                     (lambda (&rest _) (setq called t) 0)))
            (nixos--ensure-nixpkgs-root)
            (should-not called)))))))

(ert-deftest nixos-nixpkgs-path ()
  "The public wrapper returns the cached nixpkgs root."
  (let ((nixos--nixpkgs-root "/nix/store/nixpkgs-source"))
    (should (equal (nixos-nixpkgs-path) "/nix/store/nixpkgs-source"))))

(ert-deftest nixos-ensure-nixpkgs-root-failed-eval ()
  "`nixos--ensure-nixpkgs-root' stays nil when nix-instantiate fails."
  (let ((nixos--nixpkgs-root nil)
        (nix-instantiate-executable "nix-instantiate"))
    (cl-letf (((symbol-function 'call-process)
               (lambda (_program &optional _infile _destination _display &rest _args) 1)))
      (should-not (nixos--ensure-nixpkgs-root)))))

(ert-deftest nixos-callers-guard-a-missing-binary ()
  "Every caller answers nil when the binary it needs is absent."
  (let ((nix-instantiate-executable "definitely-not-a-real-binary-xyz"))
    (let ((nixos--nixpkgs-root nil))
      (should-not (nixos--ensure-nixpkgs-root)))
    (should-not (nixos--call-nix-package-expr
                 "{cand}: cand" "--argstr" "cand" "htop")))
  (let ((nix-executable "definitely-not-a-real-binary-xyz"))
    (should-not (nixos--call-flake-show "."))
    (should-not (nixos-flake-package-paths "." "x86_64-linux"))))

(defun nixos-test--section (value)
  "Return the detail section whose value path is VALUE, or nil."
  (let (found)
    (magit-map-sections
     (lambda (section)
       (when (equal (oref section value) value)
         (setq found section))))
    found))

(defun nixos-test--root-values ()
  "Return the top-level detail map keys in order."
  (mapcar (lambda (section) (car (oref section value)))
          (oref magit-root-section children)))

(ert-deftest nixos-browse-group-heading-uses-the-magit-heading-face ()
  "A group heading carries the face of a Magit heading and no colon.
The label carries that face in both `face' and `font-lock-face', as a
Magit heading is painted, and the count carries the face of a Magit
child count."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable"
         :description "Enable foo"
         :declarations ["nixos/modules/foo.nix"]))
    (nixos-test--with-rendered-option
        (gethash "services.foo.enable" nixos--options-cache)
      (goto-char (point-min))
      (should (search-forward "Declared by" nil t))
      (should (eq (get-text-property (1- (point)) 'face)
                  'magit-section-heading))
      (should (eq (get-text-property (1- (point)) 'font-lock-face)
                  'magit-section-heading))
      (should (search-forward "(1)" nil t))
      (let ((count-beg (match-beginning 0))
            (end (match-end 0)))
        (while (< count-beg end)
          (should (eq (get-text-property count-beg 'face)
                      'magit-section-child-count))
          (should (eq (get-text-property count-beg 'font-lock-face)
                      'magit-section-child-count))
          (setq count-beg (1+ count-beg))))
      (goto-char (point-min))
      (should-not (search-forward "Declared by:" nil t)))))

(ert-deftest nixos-browse-group-heading-count-follows-the-option ()
  "A group heading shows its item count only when the option asks for it."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable"
         :description "Enable foo"
         :declarations ["nixos/modules/foo.nix" "nixos/modules/bar.nix"]))
    (let ((data (gethash "services.foo.enable" nixos--options-cache)))
      (let ((magit-section-show-child-count t))
        (nixos-test--with-rendered-option data
          (goto-char (point-min))
          (should (search-forward "Declared by (2)" nil t))))
      (let ((magit-section-show-child-count nil))
        (nixos-test--with-rendered-option data
          (goto-char (point-min))
          (should (search-forward "Declared by" nil t))
          (should-not (search-forward "(2)" nil t)))))))

(ert-deftest nixos-browse-option-sections ()
  "`nixos--display-option' renders the option detail map."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable"
         :description "Enable foo"
         :type "boolean"
         :declarations ["nixos/modules/foo.nix" "nixos/modules/bar.nix"]))
    (let ((nixos--nixpkgs-root nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf))))
        (nixos--display-option
         (gethash "services.foo.enable" nixos--options-cache))
        (should (equal (nixos-test--root-values)
                       '("Name" "Type" "Default" "Description"
                         "Example" "Declared by")))
        (should (oref (nixos-test--section '("Declared by")) content))
        (should (equal (mapcar (lambda (section) (oref section value))
                               (oref (nixos-test--section '("Declared by"))
                                     children))
                       '(("Declared by" "nixos/modules/foo.nix")
                         ("Declared by" "nixos/modules/bar.nix"))))
        (should (member "Description"
                        (mapcar #'car (nixos--browse-imenu-index))))
        (kill-buffer)))))

(ert-deftest nixos-browse-fold-keeps-on-refresh ()
  "A refresh with changed data keeps the sections that a reader folded."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable"
         :description "Enable foo"
         :declarations ["nixos/modules/foo.nix"]))
    (let* ((nixos--nixpkgs-root nil)
           (option (gethash "services.foo.enable" nixos--options-cache))
           (changed (copy-nixos-option option)))
      (setf (nixos-option-description changed) "Enable foo, changed")
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf))))
        (nixos--display-option option)
        (goto-char (point-min))
        (search-forward "Declared by")
        (magit-section-toggle (magit-current-section))
        (should (oref (magit-current-section) hidden))
        (cl-letf (((symbol-function 'nixos-option)
                   (lambda (_name) (nixos--display-option changed))))
          (nixos-browse-refresh))
        (goto-char (point-min))
        (search-forward "Declared by")
        (should (oref (magit-current-section) hidden))
        ;; The body follows the heading, which may carry a child count.
        (should (invisible-p (oref (magit-current-section) content)))
        (kill-buffer)))))

(ert-deftest nixos-browse-package-sections ()
  "The package detail buffer nests its input lists and maintainers."
  (let ((meta (make-hash-table :test 'equal))
        (dep (make-hash-table :test 'equal))
        (browse-buf nil))
    (puthash "name" "htop" meta)
    (puthash "version" "3.0" meta)
    (puthash "maintainers" (vector (make-hash-table :test 'equal)) meta)
    (puthash "name" "ncurses" dep)
    (let ((info (list (cons 'meta meta)
                      (cons 'outPath "/nix/store/htop")
                      (cons 'buildInputs (vector dep))
                      (cons 'nativeBuildInputs (vector dep)))))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action)
                   (setq browse-buf buf)
                   (set-buffer buf))))
        (nixos--display-package (nixos-package-from-info "htop" info))
        (with-current-buffer browse-buf
          (should (equal (nixos-test--root-values)
                         '("Name" "Store path" "Version" "Maintainers"
                           "Build Inputs" "Native Build Inputs")))
          (should (oref (nixos-test--section '("Build Inputs")) content)))
        (kill-buffer browse-buf)))))

(ert-deftest nixos-display-option-skips-an-equal-render ()
  "A display that receives the data of the buffer keeps its text.
The sections of a skipped render survive as the same objects, so a
new object proves that the buffer was erased and built again."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable"
         :description "Enable foo"
         :declarations ["nixos/modules/foo.nix"]))
    (let ((nixos--nixpkgs-root nil)
          (option (gethash "services.foo.enable" nixos--options-cache)))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf))))
        (nixos--display-option option)
        (goto-char (point-min))
        (search-forward "Declared by")
        (let ((section (magit-current-section)))
          (nixos--display-option option)
          (should (eq (magit-current-section) section))
          ;; Data that differs renders again, which builds new sections.
          (let ((changed (copy-nixos-option option)))
            (setf (nixos-option-description changed)
                  "Enable foo, now with more text.")
            (nixos--display-option changed)
            (goto-char (point-min))
            (search-forward "Declared by")
            (should-not (eq (magit-current-section) section))))
        (kill-buffer)))))

(ert-deftest nixos-browse-table-revert-keeps-text ()
  "A revert of an unchanged table keeps the buffer text."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("a.one" :description "First")
       '("b.two" :description "Second"))
    (let ((nixos-option-groups nil)
          (buf nil))
      (cl-letf (((symbol-function 'switch-to-buffer)
                 (lambda (buffer &rest _) (setq buf buffer) (set-buffer buffer))))
        (nixos-browse-options)
        (with-current-buffer buf
          (goto-char (point-min))
          (let ((inhibit-read-only t))
            (put-text-property (point) (1+ (point)) 'nixos-test-marker t))
          (revert-buffer)
          (should (eq (get-text-property (point-min) 'nixos-test-marker) t))
          (kill-buffer))))))

(ert-deftest nixos-browse-table-revert-prints-a-new-entry ()
  "A revert prints the table again when the cache gained an entry."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("a.one" :description "First"))
    (let ((nixos-option-groups nil)
          (buf nil))
      (cl-letf (((symbol-function 'switch-to-buffer)
                 (lambda (buffer &rest _) (setq buf buffer) (set-buffer buffer))))
        (nixos-browse-options)
        (with-current-buffer buf
          (puthash "b.two"
                   (let ((entry (make-hash-table :test 'equal)))
                     (puthash "description" "Second" entry)
                     (nixos-option-from-json "b.two" entry))
                   nixos--options-cache)
          (revert-buffer)
          (goto-char (point-min))
          (should (search-forward "b.two" nil t))
          (kill-buffer))))))

(ert-deftest nixos-browse-refresh-keeps-point-on-a-field ()
  "A refresh keeps point on its field when the data above it changed."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable"
         :description "one two three"
         :declarations ["nixos/modules/foo.nix"]))
    (let* ((nixos--nixpkgs-root nil)
           (option (gethash "services.foo.enable" nixos--options-cache))
           (changed (copy-nixos-option option)))
      (setf (nixos-option-description changed)
            "one two, which runs much longer now three")
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf))))
        (nixos--display-option option)
        (goto-char (point-min))
        (search-forward "Example:")
        (let ((line (line-number-at-pos)))
          (cl-letf (((symbol-function 'nixos-option)
                     (lambda (_name) (nixos--display-option changed))))
            (nixos-browse-refresh))
          (should (equal (oref (magit-current-section) value) '("Example")))
          (should (= (line-number-at-pos) line)))
        (kill-buffer)))))

(ert-deftest nixos-browse-links-urls-in-a-text ()
  "A URL in a detail buffer becomes a link through `goto-address-mode'.
The link is an overlay, so a copy of the buffer text stays plain."
  (with-temp-buffer
    (insert "See https://example.com/foo for details.\n")
    (nixos-browse-mode)
    (should goto-address-mode)
    (jit-lock-fontify-now)
    (let ((links (cl-remove-if-not (lambda (overlay)
                                     (overlay-get overlay 'goto-address))
                                   (overlays-in (point-min) (point-max)))))
      (should links)
      (should (equal (buffer-substring-no-properties
                      (overlay-start (car links))
                      (overlay-end (car links)))
                     "https://example.com/foo"))
      (should-not (get-text-property (point-min) 'goto-address)))))

(ert-deftest nixos-browse-table-remaps-nix-ts-mode ()
  "Both table maps send `nix-ts-mode' to the Nix export command."
  (dolist (map (list nixos-browse-options-mode-map
                     nixos-browse-packages-mode-map))
    (should (eq (lookup-key map [remap nix-ts-mode])
                #'nixos-browse-export-nix))))

(ert-deftest nixos-date-inherits-org-date ()
  "`nixos-date' takes the face of an Org date, with a fallback."
  (should (equal (face-attribute 'nixos-date :inherit) '(org-date shadow))))

(ert-deftest nixos-display-option-sets-default-directory ()
  "`nixos--display-option' sets `default-directory' to first declaration."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable"
         :description "Enable foo"
         :declarations ["nixos/modules/services/foo.nix"]))
    ;; Create a fake nixpkgs tree and point the nixpkgs root at it.
    (let* ((tmp-root (make-temp-file "nixos-test-nixpkgs-" t))
           (expected-file (expand-file-name
                           "nixos/modules/services/foo.nix" tmp-root)))
      (unwind-protect
          (progn
            (make-directory (file-name-directory expected-file) t)
            (write-region "" nil expected-file)
            (let ((nixos--nixpkgs-root tmp-root))
              (cl-letf (((symbol-function 'pop-to-buffer)
                         (lambda (buf &optional _action) (set-buffer buf))))
                (nixos--display-option
                 (gethash "services.foo.enable" nixos--options-cache))
                (should (equal tmp-root default-directory))
                (kill-buffer))))
        (delete-directory tmp-root t)))))

(ert-deftest nixos-load-missing-file ()
  "Loading from a nonexistent file returns an empty hash table."
  (setq nixos--options-cache nil)
  (let ((nixos-options-json-file "/nonexistent/path/options.json"))
    (let ((result (nixos--options-load)))
      (should (hash-table-p result))
      (should (= (hash-table-count result) 0))))
  (setq nixos--packages-cache nil)
  (let ((nixos-search-json-file "/nonexistent/path/search.json"))
    (let ((result (nixos--packages-load)))
      (should (hash-table-p result))
      (should (= (hash-table-count result) 0))
      (should (null nixos--packages-keys)))))

(ert-deftest nixos-packages-load-sorted-keys ()
  "`nixos--packages-load' produces sorted `nixos--packages-keys'."
  (setq nixos--packages-cache nil)
  (let ((json (concat "{\"legacyPackages.x86_64-linux.neovim\": {},"
                       "\"legacyPackages.x86_64-linux.htop\": {},"
                       "\"legacyPackages.x86_64-linux.ahash\": {}}"))
        (nixos-search-json-file (make-temp-file "search-")))
    (unwind-protect
        (progn
          (write-region json nil nixos-search-json-file)
          (nixos--packages-load)
          (should (equal nixos--packages-keys
                         (sort (list "ahash" "htop" "neovim") #'string<))))
      (delete-file nixos-search-json-file))))

(ert-deftest nixos-packages-load-derives-prefix ()
  "`nixos--packages-load' derives the system prefix from the data."
  (setq nixos--packages-cache nil nixos--package-key-prefix nil)
  (let ((json "{\"legacyPackages.aarch64-linux.htop\": {}, \"legacyPackages.aarch64-linux.neovim\": {}}")
        (nixos-search-json-file (make-temp-file "search-")))
    (unwind-protect
        (progn
          (write-region json nil nixos-search-json-file)
          (nixos--packages-load)
          (should (equal nixos--package-key-prefix
                         "legacyPackages.aarch64-linux."))
          (should (equal nixos--packages-keys '("htop" "neovim"))))
      (delete-file nixos-search-json-file))))

(ert-deftest nixos-packages-load-every-output-kind ()
  "Keys of both output kinds lose their own prefix."
  (setq nixos--packages-cache nil nixos--package-key-prefix nil)
  (let ((json (concat "{\"legacyPackages.x86_64-linux.htop\": {},"
                      " \"packages.x86_64-linux.neovim\": {}}"))
        (nixos-search-json-file (make-temp-file "search-")))
    (unwind-protect
        (progn
          (write-region json nil nixos-search-json-file)
          (nixos--packages-load)
          (should (equal nixos--package-key-prefix
                         "legacyPackages.x86_64-linux."))
          (should (equal nixos--packages-keys '("htop" "neovim"))))
      (delete-file nixos-search-json-file))))

(ert-deftest nixos-browse-commands-autoloaded ()
  "The browse-table commands carry top-level autoload forms."
  (let ((source (with-temp-buffer
                  (insert-file-contents (expand-file-name "nixos.el"))
                  (buffer-string))))
    (should (string-match-p "(autoload 'nixos-browse-options \"nixos\"" source))
    (should (string-match-p "(autoload 'nixos-browse-packages \"nixos\"" source))))


;;; Non-interactive commands

(ert-deftest nixos-option-noninteractive ()
  "`nixos-option' with a non-nil argument works without prompting."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "Enable foo"))
    (let ((displayed nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (setq displayed buf))))
        (nixos-option "services.foo.enable")
        (should displayed)
        (should (buffer-live-p displayed))
        (with-current-buffer displayed
          (should (string-match-p "Enable foo" (buffer-string))))
        (kill-buffer displayed)))))

(ert-deftest nixos-option-noninteractive-missing ()
  "`nixos-option' signals an error for a missing option."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("foo" :description "bar"))
    (should-error (nixos-option "nonexistent"))))

(ert-deftest nixos-option-interactive-uses-collection ()
  "The option command reads a row through its collection."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "Enable foo"))
    (let ((displayed nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _arguments) "services.foo.enable"))
                ((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (setq displayed buf))))
        (call-interactively #'nixos-option))
      (should displayed)
      (when (buffer-live-p displayed)
        (kill-buffer displayed)))))

(ert-deftest nixos-package-noninteractive-no-nix-instantiate ()
  "`nixos-package' falls back to search JSON when nix-instantiate is absent."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop"
         :version "3.0"
         :description "process viewer"))
    (let ((displayed nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (setq displayed buf)))
                ;; Ensure nix-instantiate doesn't run.
                ((symbol-function 'nixos--package-meta)
                 (lambda (_) nil)))
        (nixos-package "htop")
        (should displayed)
        (should (buffer-live-p displayed))
        (with-current-buffer displayed
          (should (string-match-p "htop" (buffer-string))))
        (kill-buffer displayed)))))

(ert-deftest nixos-package-fallback-loads-the-cache-first ()
  "The JSON fallback builds its key after the cache load.
The load derives `nixos--package-key-prefix', so an unprefixed key
found nothing on a fresh session."
  (let ((nixos--packages-cache nil)
        (nixos--packages-keys nil)
        (nixos--package-key-prefix nil)
        (displayed nil))
    (cl-letf (((symbol-function 'nixos--packages-load)
               (lambda ()
                 (setq nixos--package-key-prefix
                       "legacyPackages.x86_64-linux.")
                 (setq nixos--packages-cache
                       (nixos-test--package-table
                        (nixos-test--packages-hash
                         '("legacyPackages.x86_64-linux.htop"
                           :pname "htop"
                           :version "3.0"
                           :description "process viewer"))))))
              ((symbol-function 'nixos--package-meta)
               (lambda (_) nil))
              ((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (setq displayed buf))))
      (nixos-package "htop")
      (should displayed)
      (should (buffer-live-p displayed))
      (kill-buffer displayed))))

(ert-deftest nixos-package-noninteractive-with-meta ()
  "`nixos-package' displays package metadata when `nixos--package-meta' succeeds."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :version "3.5.1" :description "process viewer"))
    (let ((displayed nil)
          (meta-ht (make-hash-table :test 'equal)))
      (puthash "description" "Interactive process viewer" meta-ht)
      (puthash "version" "3.5.1" meta-ht)
      (puthash "homepage" "https://htop.dev/" meta-ht)
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (setq displayed buf)))
                ;; Mock nixos--package-meta to return metadata with outPath.
                ((symbol-function 'nixos--package-meta)
                 (lambda (name)
                   (nixos-package-from-info
                    name
                    (list (cons 'meta meta-ht)
                          (cons 'outPath
                                "/nix/store/fmnh7ka0srnsnh7ccykyb0ml548d14hl-htop-3.5.1"))))))
        (nixos-package "htop")
        (should displayed)
        (should (buffer-live-p displayed))
        (with-current-buffer displayed
          (let ((content (buffer-string)))
            ;; Title
            (should (string-match-p "htop" content))
            ;; Store path is displayed
            (should (string-match-p "Store path:" content))
            (should (string-match-p "fmnh7ka0srnsnh7ccykyb0ml548d14hl-htop-3.5.1" content))
            ;; Description
            (should (string-match-p "Interactive process viewer" content))
            ;; Version
            (should (string-match-p "3.5.1" content))
            ;; Homepage
            (should (string-match-p "https://htop.dev/" content))
            ;; Browse metadata is set
            (should (eq nixos--browse-type 'package))
            (should (equal nixos--browse-name "htop"))
            (should (equal nixos--browse-out-path
                          "/nix/store/fmnh7ka0srnsnh7ccykyb0ml548d14hl-htop-3.5.1"))))
        (kill-buffer displayed)))))

(ert-deftest nixos-package-noninteractive-missing ()
  "`nixos-package' signals an error for a missing package."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.foo" :pname "foo"))
    (should-error (nixos-package "nonexistent"))))


;;; Completion metadata

(ert-deftest nixos-package-collection-metadata ()
  "The metadata action names the nixos-package category and annotator."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :description "viewer"))
    (let* ((table (list-collection-completion-table
                   (nixos--package-collection)))
           (meta (funcall table "" nil 'metadata)))
      (should (consp meta))
      (should (eq (car meta) 'metadata))
      (should (eq (alist-get 'category (cdr meta)) 'nixos-package))
      (should (assq 'annotation-function (cdr meta))))))


;;; Thing-at-point

(ert-deftest nixos-thing-at-point-in-nix-mode ()
  "`thing-at-point' for 'nixos-option returns a dotted identifier in nix-mode."
  (with-temp-buffer
    (nix-mode)
    (insert "services.postgresql.enable = true;")
    (goto-char (point-min))
    (search-forward "services")
    (goto-char (match-beginning 0))
    (should (equal (thing-at-point 'nixos-option)
                   "services.postgresql.enable"))))

(ert-deftest nixos-thing-at-point-rejects-what-is-no-option ()
  "`thing-at-point' returns nil without a dot or outside nix-mode."
  (with-temp-buffer
    (nix-mode)
    (insert "foo = true;")
    (goto-char (point-min))
    (search-forward "foo")
    (goto-char (match-beginning 0))
    (should-not (thing-at-point 'nixos-option)))
  (with-temp-buffer
    (fundamental-mode)
    (insert "services.foo.enable")
    (goto-char (point-min))
    (should-not (thing-at-point 'nixos-option))))

(ert-deftest nixos-thing-at-point-bounds ()
  "Bounds of 'nixos-option span the whole dotted identifier."
  (with-temp-buffer
    (nix-mode)
    (insert "{ services.postgresql.enable = true; }")
    (goto-char (point-min))
    (search-forward "services")
    (let ((bounds (bounds-of-thing-at-point 'nixos-option)))
      (should bounds)
      (should (equal (buffer-substring (car bounds) (cdr bounds))
                     "services.postgresql.enable")))))

(ert-deftest nixos-thing-at-point-provider-alist ()
  "`nixos-thing-at-point-setup' adds to `thing-at-point-provider-alist'."
  (with-temp-buffer
    (nix-mode)
    (nixos-thing-at-point-setup)
    (let ((entry (assq 'nixos-option thing-at-point-provider-alist)))
      (should entry)
      (should (eq (cdr entry) 'nixos--option-at-point)))))


;;; Browse mode

(ert-deftest nixos-browse-mode-option-buffer ()
  "Option display buffer uses `nixos-browse-mode' and stores metadata."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "Enable foo"))
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (set-buffer buf))))
        (nixos-option "services.foo.enable")
        (should (eq major-mode 'nixos-browse-mode))
        (should (eq nixos--browse-type 'option))
        (should (equal nixos--browse-name "services.foo.enable"))
        (kill-buffer))))

(ert-deftest nixos-browse-mode-package-buffer ()
  "Package display buffer stores correct browse metadata."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :description "viewer"))
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (set-buffer buf))))
      (nixos-package "htop")
      (should (eq major-mode 'nixos-browse-mode))
      (should (eq nixos--browse-type 'package))
      (should (equal nixos--browse-name "htop"))
      (kill-buffer))))

(ert-deftest nixos-browse-search-url-option ()
  "`nixos-browse-search-url' opens the correct option URL."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "bar"))
    (let ((url-called nil)
          (url-arg nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf)))
                ((symbol-function 'browse-url)
                 (lambda (url) (setq url-called t url-arg url))))
        (nixos-option "services.foo.enable")
        (nixos-browse-search-url)
        (should url-called)
        (should (string-match-p "services.foo.enable" url-arg))
        (should (string-match-p "options" url-arg))
        (kill-buffer)))))

(ert-deftest nixos-browse-search-url-package ()
  "`nixos-browse-search-url' opens the correct package URL."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :description "viewer"))
    (let ((url-called nil)
          (url-arg nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf)))
                ((symbol-function 'browse-url)
                 (lambda (url) (setq url-called t url-arg url))))
        (nixos-package "htop")
        (nixos-browse-search-url)
        (should url-called)
        (should (string-match-p "htop" url-arg))
        (should (string-match-p "packages" url-arg))
        (kill-buffer)))))

(ert-deftest nixos-browse-search-url-package-encodes-the-name ()
  "`nixos-browse-search-url' encodes a name with a URL metacharacter."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.gtk+"
         :pname "gtk+" :description "toolkit"))
    (let ((url-arg nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf)))
                ((symbol-function 'browse-url)
                 (lambda (url) (setq url-arg url))))
        (nixos-package "gtk+")
        (nixos-browse-search-url)
        (should (string-match-p "query=gtk%2B\\'" url-arg))
        (kill-buffer)))))

(ert-deftest nixos-browse-refresh-option ()
  "`nixos-browse-refresh' re-displays the option."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "foo"))
    (let ((browse-buf nil)
          (refreshed nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (setq browse-buf buf) (set-buffer buf))))
        (nixos-option "services.foo.enable")
        (should (equal nixos--browse-name "services.foo.enable"))
        ;; Now mock nixos-option and call refresh from the browse buffer.
        (cl-letf (((symbol-function 'nixos-option)
                   (lambda (name) (setq refreshed name))))
          (nixos-browse-refresh)
          (should (equal refreshed "services.foo.enable")))
        (kill-buffer browse-buf)))))


;;; Bookmarks

(ert-deftest nixos-bookmark-make-record ()
  "`nixos--bookmark-make-record' returns a bookmark record with the right handler."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "bar"))
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (set-buffer buf))))
      (nixos-option "services.foo.enable")
      (let ((rec (nixos--bookmark-make-record)))
        (should (stringp (car rec)))
        (should (eq (alist-get 'type rec) 'option))
        (should (equal (alist-get 'name rec) "services.foo.enable"))
        (should (eq (alist-get 'handler rec) 'nixos--bookmark-jump))
        (should-not (alist-get 'source rec)))
      (kill-buffer))))

(ert-deftest nixos-bookmark-jump-option ()
  "`nixos--bookmark-jump' calls `nixos-option' with the stored name."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "bar"))
    (let ((called-name nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf)))
                ((symbol-function 'nixos-option)
                 (lambda (name) (setq called-name name))))
        (nixos--bookmark-jump '((type . option)
                                (name . "services.foo.enable")))
        (should (equal called-name "services.foo.enable"))))))

(ert-deftest nixos-bookmark-jump-package ()
  "`nixos--bookmark-jump' calls `nixos-package' with the stored name."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :description "viewer"))
    (let ((called-name nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf)))
                ((symbol-function 'nixos-package)
                 (lambda (name) (setq called-name name))))
        (nixos--bookmark-jump '((type . package)
                                (name . "htop")))
        (should (equal called-name "htop"))))))

(ert-deftest nixos-bookmark-jump-package-local ()
  "`nixos--bookmark-jump' calls `nixos-package-local' for local bookmarks."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :description "viewer"))
    (let ((called-dir nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf)))
                ((symbol-function 'nixos-package-local)
                 (lambda () (setq called-dir default-directory))))
        (nixos--bookmark-jump '((type . package)
                                (name . "htop")
                                (source . (local . "/tmp/my-project/"))))
        (should (equal called-dir "/tmp/my-project/"))))))


;;; URL templates

(ert-deftest nixos-search-url-encodes-the-query ()
  "A name with a URL metacharacter is encoded, not pasted in raw.
The metacharacters of the template stay as they are."
  (should (equal (nixos--search-url "https://example.org/?a=1&q=%s"
                                    "gtk+ & a#b%c d")
                 "https://example.org/?a=1&q=gtk%2B%20%26%20a%23b%25c%20d")))


;;; Tabulated browse mode

(ert-deftest nixos-browse-options-rows ()
  "`nixos-browse-options--rows' builds the cells and filters by name."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :type "boolean" :description "Enable foo")
       '("services.bar.enable" :type "string" :description "Set bar"))
    (let ((rows (nixos-browse-options--rows)))
      (should (= (length rows) 2))
      (should (equal (sort (mapcar #'list-row-key rows) #'string<)
                     '("services.bar.enable" "services.foo.enable")))
      (let ((cells (list-row-cells
                    (cl-find "services.foo.enable" rows
                             :key #'list-row-key :test #'equal)
                    nil)))
        (should (equal (aref cells 0) "services.foo.enable"))
        (should (equal (aref cells 1) "boolean"))
        (should (equal (aref cells 2) "Enable foo"))))
    (should (equal (mapcar #'list-row-key
                           (nixos-browse-options--rows
                            '("services.bar.enable")))
                   '("services.bar.enable")))))

(ert-deftest nixos-browse-options-empty ()
  "`nixos-browse-options--rows' errors on empty cache."
  (setq nixos--options-cache (make-hash-table :test 'equal))
  (should-error (nixos-browse-options--rows)))

(ert-deftest nixos-browse-options-current-name ()
  "`nixos-browse-options--current-name' returns the row at point."
  (cl-letf (((symbol-function 'list-mode-key-at-point)
             (lambda () "services.foo.enable")))
    (should (equal (nixos-browse-options--current-name)
                   "services.foo.enable")))
  (cl-letf (((symbol-function 'list-mode-key-at-point) (lambda () nil)))
    (should-error (nixos-browse-options--current-name))))


;;; Eldoc

(ert-deftest nixos-eldoc-without-an-option ()
  "Eldoc calls nothing outside nix-mode or away from an option."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "Enable foo"))
    (with-temp-buffer
      (fundamental-mode)
      (insert "services.foo.enable")
      (goto-char (point-min))
      (let ((called nil))
        (nixos-eldoc-function (lambda (s) (setq called s)))
        (should-not called)))
    (with-temp-buffer
      (nix-mode)
      (insert "let x = 42; in x")
      (goto-char (point-min))
      (let ((called nil))
        (nixos-eldoc-function (lambda (s) (setq called s)))
        (should-not called)))))

(ert-deftest nixos-eldoc-option-at-point ()
  "Eldoc returns description when point is on a known option."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :description "Enable foo"))
    (with-temp-buffer
      (nix-mode)
      (insert "services.foo.enable = true;")
      (goto-char (point-min))
      (search-forward "services")
      (goto-char (match-beginning 0))
      (let ((result nil))
        (nixos-eldoc-function (lambda (s) (setq result s)))
        (should (equal result "Enable foo"))))))

(ert-deftest nixos-eldoc-setup ()
  "`nixos-eldoc-setup' adds to `eldoc-documentation-functions'."
  (with-temp-buffer
    (nixos-eldoc-setup)
    (should (memq #'nixos-eldoc-function eldoc-documentation-functions))))


;;; Package browse mode

(defun nixos-test--package-row (name version &optional description)
  "Return a package table row of NAME, VERSION and DESCRIPTION."
  (nixos-browse-packages--row
   (nixos-package-create
    :name name
    :version version
    :description (or description ""))))

(ert-deftest nixos-browse-packages-rows ()
  "`nixos-browse-packages--rows' builds the cells and filters by name."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :version "3.3.0" :description "process viewer")
       '("legacyPackages.x86_64-linux.neovim"
         :pname "neovim" :version "0.10" :description "editor"))
    (let ((rows (nixos-browse-packages--rows)))
      (should (= (length rows) 2))
      (should (equal (sort (mapcar #'list-row-key rows) #'string<)
                     '("htop" "neovim")))
      (let ((cells (list-row-cells
                    (cl-find "htop" rows :key #'list-row-key :test #'equal)
                    nil)))
        (should (equal (aref cells 0) "htop"))
        (should (equal (aref cells 1) "3.3.0"))
        (should (equal (aref cells 2) "process viewer"))))
    (should (equal (mapcar #'list-row-key
                           (nixos-browse-packages--rows '("htop")))
                   '("htop")))))

(ert-deftest nixos-browse-packages-version-sort ()
  "The Version column compares versions, not printed strings.
A numeric column reads better right-aligned, because the last digit
of two versions agrees when the lengths differ."
  (with-temp-buffer
    (nixos-browse-packages-mode)
    (let ((sorter (nth 2 (aref tabulated-list-format 1)))
          (older (nixos-test--package-row "a" "1.9"))
          (newer (nixos-test--package-row "b" "1.10")))
      (should (functionp sorter))
      (should (funcall sorter older newer))
      (should-not (funcall sorter newer older)))
    (should (plist-get (nthcdr 3 (aref tabulated-list-format 1))
                       :right-align))))

(ert-deftest nixos-browse-packages-version-print-order ()
  "A version sort prints 1.9 above 1.10."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.old"
         :pname "old" :version "1.9" :description "older")
       '("legacyPackages.x86_64-linux.new"
         :pname "new" :version "1.10" :description "newer"))
    (with-temp-buffer
      (nixos-browse-packages-mode)
      (nixos--browse-table-refresh)
      (list-mode-set-sort "Version")
      (goto-char (point-min))
      (should (equal (tabulated-list-get-id) "old"))
      (forward-line 1)
      (should (equal (tabulated-list-get-id) "new")))))

(ert-deftest nixos-browse-table-refresh-from-filter ()
  "The table modes build rows from a buffer-local function."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :type "boolean" :description "foo")
       '("services.bar.enable" :type "string" :description "bar"))
    (with-temp-buffer
      (nixos-browse-options-mode)
      (should (functionp nixos--browse-table-rows-function))
      (should (eq list-mode-refresh-function #'nixos--browse-table-refresh))
      (should (eq revert-buffer-function #'list-mode-revert))
      (nixos--browse-table-refresh)
      (should (= (length list-mode-rows) 2))
      (setq-local nixos--browse-name-list '("services.foo.enable"))
      (nixos--browse-table-refresh)
      (should (equal (mapcar #'list-row-key list-mode-rows)
                     '("services.foo.enable"))))))


(ert-deftest nixos-browse-options-revert-keeps-filter ()
  "`revert-buffer' re-reads the entries and keeps the filter."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :type "boolean" :description "foo")
       '("services.bar.enable" :type "string" :description "bar"))
    (let ((nixos-option-groups nil))
      (with-temp-buffer
        (nixos-browse-options-mode)
        (setq-local nixos--browse-name-list '("services.foo.enable"))
        (nixos--browse-table-refresh)
        (revert-buffer)
        (goto-char (point-min))
        (should (equal (tabulated-list-get-id) "services.foo.enable"))
        (forward-line 1)
        (should (eobp))))))

(ert-deftest nixos-option-group-name ()
  "The group of an option is its first dotted segment."
  (should (equal (nixos--option-group-name "services.nginx.enable")
                 "services"))
  (should (equal (nixos--option-group-name "boot.kernelPackages")
                 "boot"))
  (should (equal (nixos--option-group-name "enable")
                 nixos--option-group-other)))

(ert-deftest nixos-group-entries-buckets-and-orders ()
  "`nixos--group-entries' buckets entries and sorts group names."
  (let ((groups (nixos--group-entries
                 '(("services.b" ["services.b" "b"])
                   ("boot.a" ["boot.a" "a"])
                   ("services.a" ["services.a" "a"]))
                 #'nixos--option-group-name)))
    (should (equal (mapcar (lambda (group)
                             (substring-no-properties (car group)))
                           groups)
                   '("boot" "services")))
    (should (equal (mapcar #'car (cdr (nth 1 groups)))
                   '("services.b" "services.a")))))

(ert-deftest nixos-browse-options-groups ()
  "The options table prints a group header per top-level attribute."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.b.enable" :type "boolean" :description "b")
       '("boot.a.enable" :type "boolean" :description "a"))
    (with-temp-buffer
      (nixos-browse-options-mode)
      (nixos--browse-table-refresh)
      (goto-char (point-min))
      (should (equal (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position))
                     "boot"))
      (should-not (tabulated-list-get-id))
      (forward-line 1)
      (should (equal (tabulated-list-get-id) "boot.a.enable")))))

(ert-deftest nixos-browse-options-groups-off ()
  "`nixos-option-groups' nil prints one flat table."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.b.enable" :type "boolean" :description "b")
       '("boot.a.enable" :type "boolean" :description "a"))
    (let ((nixos-option-groups nil))
      (with-temp-buffer
        (nixos-browse-options-mode)
        (nixos--browse-table-refresh)
        (goto-char (point-min))
        (should (equal (tabulated-list-get-id) "boot.a.enable"))))))

(ert-deftest nixos-browse-options-sort-by-column ()
  "A column sort orders the rows and keeps its key for a bookmark."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :type "string" :description "foo")
       '("boot.bar.enable" :type "boolean" :description "bar"))
    (let ((nixos-option-groups nil))
      (with-temp-buffer
        (nixos-browse-options-mode)
        (nixos--browse-table-refresh)
        (list-mode-set-sort "Type")
        (goto-char (point-min))
        (should (equal (tabulated-list-get-id) "boot.bar.enable"))
        (should (equal (list-mode-sort-key) '("Type")))
        (list-mode-set-sort "Type" t)
        (goto-char (point-min))
        (should (equal (tabulated-list-get-id) "services.foo.enable"))))))


;;; Browse table mouse and menu

(defmacro nixos-test--with-option-table (&rest body)
  "Evaluate BODY in a printed option table buffer without groups.
Point sits on the first row.  The selected window shows the buffer,
so a posn reads the row."
  (declare (indent 0))
  `(nixos-test--with-options
       (nixos-test--options-hash
        '("boot.a.enable" :type "boolean" :description "a")
        '("services.b.enable" :type "boolean" :description "b"))
     (let ((nixos-option-groups nil))
       (with-temp-buffer
         (nixos-browse-options-mode)
         (nixos--browse-table-refresh)
         (set-window-buffer (selected-window) (current-buffer))
         (goto-char (point-min))
         ,@body))))

(ert-deftest nixos-browse-table-row-help-properties ()
  "A printed row carries mouse help and a name-only mouse face."
  (nixos-test--with-option-table
    (should (equal (get-text-property (point-min) 'help-echo)
                   nixos--browse-table-mouse-help))
    (let ((name-start (+ (point-min) tabulated-list-padding)))
      (should (eq (get-text-property name-start 'mouse-face) 'highlight))
      (should-not (get-text-property (+ name-start (length "boot.a.enable"))
                                     'mouse-face)))))

(ert-deftest nixos-browse-table-row-help-wide-name ()
  "The name-only `mouse-face' spans the characters of a wide name.
A buffer position counts characters and a display column counts
width, so the span must not reach into the blank padding."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.日本"
         :pname "日本" :version "1.0" :description "wide"))
    (with-temp-buffer
      (nixos-browse-packages-mode)
      (nixos--browse-table-refresh)
      (goto-char (point-min))
      (search-forward "日本")
      (let ((beg (match-beginning 0))
            (end (match-end 0)))
        (should (eq (get-text-property beg 'mouse-face) 'highlight))
        (should (eq (get-text-property (1- end) 'mouse-face) 'highlight))
        (should-not (get-text-property end 'mouse-face))))))


(ert-deftest nixos-browse-table-package-column-properties ()
  "The version column sorts as a version and right-aligns."
  (should (eq 'nixos--package-version-lessp
              (nth 2 (aref (nixos--package-columns) 1))))
  (should (eq t (plist-get (nthcdr 3 (aref (nixos--package-columns) 1))
                           :right-align))))

(ert-deftest nixos-browse-table-row-visit-opens-details ()
  "A row opens its detail buffer through `list-row-visit'."
  (nixos-test--with-option-table
    (let ((opened nil))
      (cl-letf (((symbol-function 'nixos-option)
                 (lambda (name) (setq opened name))))
        (list-row-visit (list-mode-row-at-point)))
      (should (equal opened "boot.a.enable")))))

(ert-deftest nixos-browse-table-maps-the-row-keys ()
  "RET visits, S sorts through the library, and a toggle does nothing."
  (dolist (pair (list (cons nixos-browse-options-mode-map
                            'nixos-browse-options-visit)
                      (cons nixos-browse-packages-mode-map
                            'nixos-browse-packages-visit)))
    (let ((map (car pair)))
      (should (eq (lookup-key map (kbd "RET")) (cdr pair)))
      (should (eq (keymap-lookup map "S") #'list-mode-sort))
      (should (eq (keymap-lookup map "TAB") #'ignore))
      (should (eq (lookup-key map [remap tabulated-list-sort])
                  #'list-mode-sort)))))

(ert-deftest nixos-browse-table-row-at-event ()
  "A mouse event reads the row under the pointer."
  (nixos-test--with-option-table
    (let ((event (list 'mouse-2 (list (selected-window) (point)
                                      '(0 . 0) nil 0))))
      (should (equal (list-row-key (nixos--browse-table-row-at-event event))
                     "boot.a.enable")))))

(ert-deftest nixos-browse-table-other-window-action ()
  "The `other-window' command passes the display action once."
  (nixos-test--with-option-table
    (let ((seen-action 'none))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional action)
                   (setq seen-action action)
                   (set-buffer buf))))
        (nixos-browse-table-other-window))
      (should (eq seen-action #'display-buffer-other-window))
      (should-not nixos-display-buffer-action))))

(ert-deftest nixos-browse-table-other-window-mouse-action ()
  "The mouse command opens the clicked row in another window.
It reads the mode of the clicked buffer, which a click does not
select."
  (nixos-test--with-option-table
    (let ((seen-action 'none)
          (window (selected-window)))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional action)
                   (setq seen-action action)
                   (set-buffer buf))))
        (nixos-browse-table-other-window-mouse
         (list 'mouse-2 (list (selected-window) (point) '(0 . 0) nil 0)))
        (should (eq seen-action #'display-buffer-other-window))
        (setq seen-action 'none)
        (with-temp-buffer
          (nixos-browse-table-other-window-mouse
           (list 'mouse-1 (list window (point-min) '(0 . 0) nil 0))))
        (should (eq seen-action #'display-buffer-other-window))))))

(ert-deftest nixos-browse-table-copy-name ()
  "`nixos-browse-table-copy-name' copies the entry name."
  (nixos-test--with-option-table
    (kill-new "")
    (nixos-browse-table-copy-name)
    (should (equal (current-kill 0) "boot.a.enable"))))

(ert-deftest nixos-browse-table-context-menu ()
  "The context menu names the row commands, and skips a blank line."
  (nixos-test--with-option-table
    (let* ((menu (make-sparse-keymap))
           (click (list 'mouse-3 (list (selected-window) (point)
                                       '(0 . 0) nil 0)))
           (filled (nixos-browse-table-context-menu menu click)))
      (should (lookup-key filled [nixos-browse-table-open]))
      (should (lookup-key filled [nixos-browse-table-open-other-window]))
      (should (lookup-key filled [nixos-browse-table-copy-name]))
      (should (lookup-key filled [nixos-browse-table-export-markdown]))
      (should (lookup-key filled [nixos-browse-table-export-nix]))
      (should (lookup-key filled [nixos-browse-table-refresh])))))


;;; Column fitting


(ert-deftest nixos-browse-table-cell-text ()
  "A cell reads as plain text whatever its shape."
  (should (equal (nixos--browse-table-cell-text
                  (propertize "htop" 'face 'bold))
                 "htop"))
  (should (equal (nixos--browse-table-cell-text (cons "label" '(help-echo "x")))
                 "label"))
  (should (equal (nixos--browse-table-cell-text nil) "")))


(ert-deftest nixos-package-version-lessp-empty-last ()
  "An entry without a version sorts after one that has a version."
  (let ((empty (nixos-test--package-row "a" "" "d"))
        (full (nixos-test--package-row "b" "1.0" "d")))
    (should-not (nixos--package-version-lessp empty full))
    (should (nixos--package-version-lessp full empty))
    (should-not (nixos--package-version-lessp empty empty))))

(ert-deftest nixos-browse-packages-version-sort-empty-last ()
  "A version sort puts the entries without a version last."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.empty"
         :pname "empty" :version "" :description "none")
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :version "3.3.0" :description "viewer"))
    (with-temp-buffer
      (nixos-browse-packages-mode)
      (nixos--browse-table-refresh)
      (list-mode-set-sort "Version")
      (goto-char (point-min))
      (should (equal (tabulated-list-get-id) "htop"))
      (forward-line 1)
      (should (equal (tabulated-list-get-id) "empty")))))


;;; Export

(defmacro nixos-test--with-package-table (&rest body)
  "Evaluate BODY in a printed package table buffer.
Point sits on the first row, and the selected window shows the
buffer."
  (declare (indent 0))
  `(nixos-test--with-packages
       (nixos-test--packages-hash
        '("legacyPackages.x86_64-linux.htop"
          :pname "htop" :version "3.0" :description "viewer")
        '("legacyPackages.x86_64-linux.7off"
          :pname "7off" :version "1.0" :description "odd"))
     (with-temp-buffer
       (nixos-browse-packages-mode)
       (nixos--browse-table-refresh)
       (goto-char (point-min))
       ,@body)))

(ert-deftest nixos-export-cell-plain-text ()
  "`nixos--export-cell' strips properties and flattens whitespace."
  (should (equal (nixos--export-cell
                  (propertize "two  lines\nhere" 'face 'bold))
                 "two lines here"))
  (should (equal (nixos--export-cell (cons "label" '(help-echo "x")))
                 "label"))
  (should (equal (nixos--export-cell nil) "")))

(ert-deftest nixos-export-markdown-table ()
  "`nixos--export-markdown' writes the format columns and every row."
  (nixos-test--with-package-table
    (let ((text (nixos--export-markdown (nixos--browse-table-rows))))
      (should (string-prefix-p "| Package | Version | Description |\n" text))
      (should (string-match-p "^| --- | --- | --- |$" text))
      (should (string-match-p "^| htop | 3\\.0 | viewer |$" text))
      (should (string-match-p "^| 7off | 1\\.0 | odd |$" text)))))

(ert-deftest nixos-export-follows-the-printed-order ()
  "The export lists the rows in the order of the buffer, groups included."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("boot.loader.enable" :type "string" :description "b")
       '("services.nginx.enable" :type "boolean" :description "a")
       '("zzz" :type "boolean" :description "z"))
    (with-temp-buffer
      (nixos-browse-options-mode)
      (nixos--browse-table-refresh)
      (list-mode-set-sort "Type")
      (let ((printed (let (keys)
                       (save-excursion
                         (goto-char (point-min))
                         (while (not (eobp))
                           (when-let* ((id (tabulated-list-get-id)))
                             (push id keys))
                           (forward-line 1))
                         (nreverse keys)))))
        (should (equal (mapcar #'car (nixos--browse-table-rows)) printed))))))

(ert-deftest nixos-export-markdown-escapes-pipe ()
  "A pipe in a cell is escaped, so the table keeps its shape."
  (nixos-test--with-option-table
    (let ((rows (nixos--browse-table-rows)))
      (setcdr (car rows) (vector "a|b" "type" "desc"))
      (should (string-search "a\\|b" (nixos--export-markdown rows))))))

(ert-deftest nixos-export-nix-attributes ()
  "`nixos--export-nix' quotes a segment that is no identifier."
  (should (equal (nixos--export-nix
                  '(("htop" . ["htop" "3.0" "viewer"])
                    ("chickenPackages_5.chickenEggs.7off" . ["x" "" ""])))
                 (concat "[\n"
                         "  pkgs.htop\n"
                         "  pkgs.chickenPackages_5.chickenEggs.\"7off\"\n"
                         "]\n"))))

(ert-deftest nixos-export-nix-escapes-interpolation ()
  "A quoted attribute name escapes the interpolation opener."
  (should (equal (nixos--export-nix
                  '(("a.${x}.b" . ["x" "" ""])))
                 (concat "[\n"
                         "  pkgs.a.\"\\${x}\".b\n"
                         "]\n"))))

(ert-deftest nixos-browse-export-markdown-buffer ()
  "The markdown command fills a read-only buffer."
  (nixos-test--with-package-table
    (let ((buffer nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (setq buffer buf)))
                ((symbol-function 'nixos--ensure-nixpkgs-root) (lambda () nil)))
        (nixos-browse-export-markdown))
      (should buffer)
      (with-current-buffer buffer
        (should (derived-mode-p 'special-mode))
        (should buffer-read-only)
        (should (string-match-p "^| Package |" (buffer-string)))))))

(ert-deftest nixos-browse-export-nix-buffer ()
  "The Nix command writes a package list and refuses an option table."
  (nixos-test--with-package-table
    (let ((buffer nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (setq buffer buf)))
                ((symbol-function 'nixos--ensure-nixpkgs-root) (lambda () nil)))
        (nixos-browse-export-nix))
      (with-current-buffer buffer
        (should (string-match-p "pkgs.htop" (buffer-string)))
        (should (string-match-p "pkgs.\"7off\"" (buffer-string))))))
  (nixos-test--with-option-table
    (should-error (nixos-browse-export-nix) :type 'user-error)))

(ert-deftest nixos-browse-table-remaps-the-export-major-modes ()
  "A key bound to a major mode exports the table instead.
A user key that runs `nix-mode' or `markdown-ts-mode' anywhere turns
into the matching export while point sits in a table."
  (nixos-test--with-package-table
    (should (eq (command-remapping 'nix-mode) 'nixos-browse-export-nix))
    (should (eq (command-remapping 'markdown-ts-mode)
                'nixos-browse-export-markdown))))


;;; Embark

(ert-deftest nixos-search-names-substring ()
  "`nixos--search-names' filters both types by substring."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.htop.enable" :description "a")
       '("services.foo.enable" :description "b"))
    (should (equal (nixos--search-names 'option "htop")
                   '("services.htop.enable"))))
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop" :pname "htop")
       '("legacyPackages.x86_64-linux.neovim" :pname "neovim"))
    (should (equal (nixos--search-names 'package "htop") '("htop")))))

(ert-deftest nixos-embark-export-names ()
  "Embark export hands its candidates to the matching browse command."
  (let ((called nil))
    (cl-letf (((symbol-function 'nixos-browse-options)
               (lambda (names &optional _prefix) (setq called names)))
              ((symbol-function 'nixos-browse-packages)
               (lambda (names &optional _prefix) (setq called names))))
      (nixos--embark-export-option '("a" "b"))
      (should (equal called '("a" "b")))
      (nixos--embark-export-package '("htop" "neovim"))
      (should (equal called '("htop" "neovim"))))))

(ert-deftest nixos-embark-browse-urls ()
  "Embark URL actions delegate to `browse-url'."
  (let ((url-called nil))
    (cl-letf (((symbol-function 'browse-url)
               (lambda (url) (setq url-called url))))
      (nixos--embark-browse-option-url "services.foo")
      (should (string-match-p "services.foo" url-called))
      (should (string-match-p "options" url-called))
      (setq url-called nil)
      (nixos--embark-browse-package-url "htop")
      (should (string-match-p "htop" url-called))
      (should (string-match-p "packages" url-called)))))

;;; Memoization

(ert-deftest nixos-package-meta-memoized ()
  "`nixos--package-meta' memoizes per-package and distinguishes keys."
  (let ((nixos--package-meta-cache nil)
        (call-count 0))
    (cl-letf (((symbol-function 'nixos--call-nix-package-expr)
               (lambda (_expr &rest _extra-args)
                 (setq call-count (1+ call-count))
                 ;; Return a cons (ALIST . "") matching the expected format.
                 (let* ((meta (make-hash-table :test 'equal))
                        (pkg (if (= call-count 1) "htop" "neovim")))
                   (puthash "description" (format "%s viewer" pkg) meta)
                   (puthash "version" (if (string= pkg "htop") "3.5.1" "0.10") meta)
                   (cons (list (cons 'meta meta)
                               (cons 'outPath (format "/nix/store/%s-path" pkg))
                               (cons 'version (if (string= pkg "htop") "3.5.1" "0.10"))
                               (cons 'buildInputs [])
                               (cons 'nativeBuildInputs [])
                               (cons 'pname pkg)
                               (cons 'repository (format "https://github.com/org/%s" pkg)))
                         "")))))
      ;; First call: htop, should compute.
      (let ((result (nixos--package-meta "htop")))
        (should result)
        (should (nixos-package-p result))
        (should (hash-table-p (nixos-package-meta result)))
        (should (equal (nixos-package-out-path result) "/nix/store/htop-path"))
        (should (= call-count 1)))
      ;; Second call: htop again, should be cached.
      (let ((result (nixos--package-meta "htop")))
        (should result)
        (should (equal (nixos-package-out-path result) "/nix/store/htop-path"))
        (should (= call-count 1)))
      ;; Third call: neovim, should compute fresh (different key).
      (let ((result (nixos--package-meta "neovim")))
        (should result)
        (should (equal (nixos-package-out-path result) "/nix/store/neovim-path"))
        (should (= call-count 2)))
      ;; Fourth call: neovim cached.
      (let ((result (nixos--package-meta "neovim")))
        (should result)
        (should (equal (nixos-package-out-path result) "/nix/store/neovim-path"))
        (should (= call-count 2))))))


;;; URL package support

(ert-deftest nixos-parse-package-result-valid ()
  "`nixos--parse-package-result' reads a vector and tolerates nulls."
  (let* ((meta (make-hash-table :test 'equal))
         (vec (vector meta "/nix/store/pkg" "1.0" [] [] nil nil)))
    (puthash "description" "Test package" meta)
    (puthash "version" "1.0" meta)
    (let ((result (nixos--parse-package-result vec)))
      (should (consp result))
      (should (string= (cdr result) ""))
      (let ((alist (car result)))
        (should (equal (alist-get 'outPath alist) "/nix/store/pkg"))
        (should (eq (alist-get 'meta alist) meta))
        (should (equal (alist-get 'version alist) "1.0")))))
  (let* ((meta (make-hash-table :test 'equal))
         (vec (vector meta :null :null [] [] :json-false :json-false)))
    (puthash "description" "Null-safe" meta)
    (let ((result (nixos--parse-package-result vec)))
      (should (consp result))
      (should (string= (cdr result) ""))
      (let ((alist (car result)))
        (should-not (alist-get 'outPath alist))
        (should-not (alist-get 'version alist))
        (should-not (alist-get 'pname alist))
        (should-not (alist-get 'repository alist))))))

(ert-deftest nixos-parse-package-result-invalid ()
  "`nixos--parse-package-result' returns an error for non-vectors."
  (let ((result (nixos--parse-package-result "not-a-vector")))
    (should (consp result))
    (should-not (car result))
    (should (string-match-p "Unexpected JSON type" (cdr result)))
    (should (string-match-p "expected array" (cdr result)))))

(ert-deftest nixos-package-url-noninteractive ()
  "`nixos-package-url' displays package metadata from a mock URL."
  (let ((displayed nil)
        (meta-ht (make-hash-table :test 'equal)))
    (puthash "description" "A URL package" meta-ht)
    (puthash "version" "2.0" meta-ht)
    (puthash "homepage" "https://example.com/" meta-ht)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (setq displayed buf) (set-buffer buf)))
              ((symbol-function 'nixos--call-nix-url-expr)
               (lambda (_url)
                 (let ((vec (vector meta-ht
                                    "/nix/store/urlpkg"
                                    "2.0"
                                    '[] '[]
                                    "urlpkgname"
                                    nil)))
                   (nixos--parse-package-result vec)))))
      (nixos-package-url "https://example.com/archive.tar.gz")
      (should displayed)
      (should (buffer-live-p displayed))
      (with-current-buffer displayed
        (let ((content (buffer-string)))
          (should (string-match-p "urlpkgname" content))
          (should (string-match-p "A URL package" content))
          (should (string-match-p "2.0" content))
          (should (string-match-p "https://example.com/" content))
          (should (string-match-p "/nix/store/urlpkg" content))
          ;; Browse metadata is set
          (should (eq nixos--browse-type 'package))
          (should (equal nixos--browse-name "urlpkgname"))
          (should (equal nixos--browse-out-path "/nix/store/urlpkg"))
          ;; URL source is set
          (should (equal nixos--browse-source
                         '(url . "https://example.com/archive.tar.gz")))))
      (kill-buffer displayed))))

(ert-deftest nixos-package-url-error ()
  "`nixos-package-url' signals an error when nix-instantiate fails."
  (cl-letf (((symbol-function 'nixos--call-nix-url-expr)
             (lambda (_url) (cons nil "fetch failed"))))
    (should-error (nixos-package-url "https://example.com/bad.tar.gz"))))

(ert-deftest nixos-browse-refresh-url ()
  "`nixos-browse-refresh' re-evaluates the URL for URL packages."
  (let ((browse-buf nil)
        (refreshed nil)
        (meta-ht (make-hash-table :test 'equal)))
    (puthash "description" "refresh test" meta-ht)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (setq browse-buf buf) (set-buffer buf)))
              ((symbol-function 'nixos--call-nix-url-expr)
               (lambda (_url)
                 (let ((vec (vector meta-ht "/nix/store/ref" "1.0" '[] '[] "refpkg" nil)))
                   (nixos--parse-package-result vec)))))
      (nixos-package-url "https://example.com/pkg.tar.gz")
      (should (equal nixos--browse-source
                     '(url . "https://example.com/pkg.tar.gz")))
      (cl-letf (((symbol-function 'nixos-package-url)
                 (lambda (url) (setq refreshed url))))
        (nixos-browse-refresh)
        (should (equal refreshed "https://example.com/pkg.tar.gz")))
      (kill-buffer browse-buf))))

(ert-deftest nixos-browse-refresh-local ()
  "`nixos-browse-refresh' dispatches local-source packages to `nixos-package-local'."
  (let ((browse-buf nil)
        (refreshed nil)
        (meta-ht (make-hash-table :test 'equal))
        (proj-dir (make-temp-file "nixos-local-" t)))
    (puthash "description" "local pkg" meta-ht)
    (unwind-protect
        (progn
          (write-region "{ pkgs ? import <nixpkgs> {} }: pkgs.hello" nil
                        (expand-file-name "default.nix" proj-dir))
          (cl-letf (((symbol-function 'pop-to-buffer)
                     (lambda (buf &optional _action) (setq browse-buf buf) (set-buffer buf)))
                    ((symbol-function 'nixos--call-nix-package-expr)
                     (lambda (_expr &rest _args)
                       (cons (list (cons 'meta meta-ht)
                                   (cons 'outPath "/nix/store/local"))
                             ""))))
            (let ((default-directory proj-dir))
              (nixos-package-local))
            (should (equal nixos--browse-source
                           (cons 'local proj-dir)))
            (cl-letf (((symbol-function 'nixos-package-local)
                       (lambda () (setq refreshed t))))
              (nixos-browse-refresh)
              (should (eq refreshed t)))
            (kill-buffer browse-buf)))
      (delete-directory proj-dir t))))

(ert-deftest nixos-value-to-string ()
  "`nixos--value-to-string' converts JSON values to strings."
  (should (null (nixos--value-to-string nil)))
  (should (null (nixos--value-to-string :null)))
  (should (equal (nixos--value-to-string "hi") "hi"))
  (should (equal (nixos--value-to-string 42) "42"))
  (should (equal (nixos--value-to-string 3.5) "3.5"))
  (should (equal (nixos--value-to-string t) "true"))
  (should (equal (nixos--value-to-string :json-false) "false"))
  (should (equal (nixos--value-to-string (make-hash-table :test 'equal)) "{}"))
  (should (equal (nixos--value-to-string 'sym) "sym")))

(ert-deftest nixos-display-package-sets-default-directory ()
  "`nixos--display-package' uses the store path, or a temp dir as fallback."
  (let* ((store-dir (make-temp-file "nixos-store-" t))
         (temporary-file-directory "/tmp/nixos-test-temp/")
         (browse-buf nil))
    (unwind-protect
        (cl-letf (((symbol-function 'pop-to-buffer)
                   (lambda (buf &optional _action)
                     (setq browse-buf buf)
                     (set-buffer buf))))
          (dolist (case (list (cons store-dir (file-name-as-directory store-dir))
                              (cons "/nix/store/does-not-exist"
                                    (file-name-as-directory
                                     temporary-file-directory))
                              (cons nil
                                    (file-name-as-directory
                                     temporary-file-directory))))
            (nixos--display-package
             (nixos-package-from-info
              "htop" (and (car case) (list (cons 'outPath (car case))))))
            (with-current-buffer browse-buf
              (should (equal default-directory (cdr case))))
            (kill-buffer browse-buf)))
      (delete-directory store-dir t))))

(ert-deftest nixos-display-package-deps ()
  "`nixos--display-package' renders buildInputs/nativeBuildInputs with store paths."
  (let ((meta (make-hash-table :test 'equal))
        (browse-buf nil))
    (puthash "name" "htop" meta)
    (puthash "version" "3.0" meta)
    (puthash "description" "process viewer" meta)
    (let ((info (list (cons 'meta meta)
                      (cons 'outPath "/nix/store/htop")
                      (cons 'buildInputs
                            (vector (let ((h (make-hash-table :test 'equal)))
                                      (puthash "name" "ncurses" h)
                                      (puthash "storePath" "/nix/store/ncurses" h)
                                      h)))
                      (cons 'nativeBuildInputs
                            (vector (let ((h (make-hash-table :test 'equal)))
                                      (puthash "name" "python3" h)
                                      (puthash "storePath" "/nix/store/python3" h)
                                      h))))))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action) (setq browse-buf buf) (set-buffer buf))))
        (nixos--display-package (nixos-package-from-info "htop" info))
        (with-current-buffer browse-buf
          (should (string-match-p "ncurses" (buffer-string)))
          (should (string-match-p "/nix/store/ncurses" (buffer-string)))
          (should (string-match-p "python3" (buffer-string)))
          (should (string-match-p "/nix/store/python3" (buffer-string))))
        (kill-buffer browse-buf)))))

(ert-deftest nixos-display-package-license-face ()
  "The license value carries the `nixos-license' face."
  (let ((meta (make-hash-table :test 'equal))
        (license (make-hash-table :test 'equal))
        (browse-buf nil))
    (puthash "name" "htop" meta)
    (puthash "fullName" "GNU General Public License v2.0 only" license)
    (puthash "license" license meta)
    (let ((info (list (cons 'meta meta)
                      (cons 'outPath "/nix/store/htop"))))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action)
                   (setq browse-buf buf)
                   (set-buffer buf))))
        (nixos--display-package (nixos-package-from-info "htop" info))
        (with-current-buffer browse-buf
          (goto-char (point-min))
          (should (search-forward "GNU General Public License" nil t))
          (should (eq (get-text-property (match-beginning 0) 'face)
                      'nixos-license))
          (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                      'nixos-license)))
        (kill-buffer browse-buf)))))

(ert-deftest nixos-reference-value-types-a-reference ()
  "A URL or forge reference becomes a url record, a path a list-path."
  (dolist (url '("https://example.com/x"
                 "git+https://example.com/x"
                 "git+file:///tmp/x?ref=abc"
                 "file:///tmp/x"
                 "path:/tmp/x"
                 "github:owner/repo"
                 "github:owner/repo?dir=sub"))
    (should (eq (type-of (nixos--url-value url)) 'url))
    (should (eq (type-of (nixos--reference-value url)) 'url)))
  (should (equal (nixos--url-value "plain") "plain"))
  (let ((path (nixos--reference-value "/nix/store/abc-source")))
    (should (list-path-p path))
    (should (equal (list-path-path path) "/nix/store/abc-source")))
  (should (equal (nixos--reference-value "plain") "plain"))
  (should-not (nixos--reference-value nil)))

(ert-deftest nixos-forge-ref-url-expands-a-known-forge ()
  "A known forge prefix becomes its web URL, and a pin keeps the commit."
  (should (equal (nixos--forge-ref-url "github:owner/repo")
                 "https://github.com/owner/repo"))
  (should (equal (nixos--forge-ref-url "github:owner/repo/abc123")
                 "https://github.com/owner/repo/tree/abc123"))
  (should (equal (nixos--forge-ref-url "gitlab:owner/repo")
                 "https://gitlab.com/owner/repo"))
  (should (equal (nixos--forge-ref-url "gitlab:owner/repo/abc123")
                 "https://gitlab.com/owner/repo/-/tree/abc123"))
  (should (equal (nixos--forge-ref-url "sourcehut:~owner/repo/abc123")
                 "https://git.sr.ht/~owner/repo/tree/abc123"))
  (should-not (nixos--forge-ref-url "git:https://example.com/repo"))
  (should-not (nixos--forge-ref-url "github:owner"))
  (should-not (nixos--forge-ref-url "github:owner/repo?dir=sub"))
  (should-not (nixos--forge-ref-url "/nix/store/abc-source"))
  (should-not (nixos--forge-ref-url nil)))

(ert-deftest nixos-forge-commit-url-expands-a-known-forge ()
  "A pinned forge reference becomes its commit page URL."
  (should (equal (nixos--forge-commit-url "github:owner/repo/abc123")
                 "https://github.com/owner/repo/commit/abc123"))
  (should (equal (nixos--forge-commit-url "gitlab:owner/repo/abc123")
                 "https://gitlab.com/owner/repo/-/commit/abc123"))
  (should (equal (nixos--forge-commit-url "sourcehut:~owner/repo/abc123")
                 "https://git.sr.ht/~owner/repo/commit/abc123"))
  (should-not (nixos--forge-commit-url "github:owner/repo"))
  (should-not (nixos--forge-commit-url "github:owner/repo?dir=sub"))
  (should-not (nixos--forge-commit-url "plain"))
  (should-not (nixos--forge-commit-url nil)))

(ert-deftest nixos-flake-commit-value ()
  "A revision becomes a commit with a local directory or forge URL."
  (let ((meta (make-hash-table :test 'equal))
        (locked (make-hash-table :test 'equal)))
    (puthash "type" "github" locked)
    (puthash "owner" "owner" locked)
    (puthash "repo" "repo" locked)
    (puthash "locked" locked meta)
    (let ((commit (nixos--flake-commit meta "f00d")))
      (should-not (nixos-commit-directory commit))
      (should (equal (nixos-commit-url commit)
                     "https://github.com/owner/repo/commit/f00d"))))
  (let ((meta (make-hash-table :test 'equal))
        (locked (make-hash-table :test 'equal)))
    (puthash "type" "git" locked)
    (puthash "url" "file:///tmp/repo" locked)
    (puthash "locked" locked meta)
    (let ((commit (nixos--flake-commit meta "f00d")))
      (should (equal (nixos-commit-directory commit) "/tmp/repo"))
      (should-not (nixos-commit-url commit))))
  (let ((meta (make-hash-table :test 'equal)))
    (puthash "url" "git+file:///tmp/repo?ref=main" meta)
    (should (equal (nixos--flake-commit-directory meta) "/tmp/repo")))
  (let ((meta (make-hash-table :test 'equal)))
    (puthash "url" "github:owner/repo/f00d?narHash=sha" meta)
    (let ((commit (nixos--flake-commit meta "f00d")))
      (should (equal (nixos-commit-url commit)
                     "https://github.com/owner/repo/commit/f00d")))))

(ert-deftest nixos-commit-visits-locally-or-by-url ()
  "A commit visits its local repository through Magit, else its URL."
  (let* ((dir (make-temp-file "nixos-commit-" t))
         (commit (nixos-commit-create :revision "f00d" :directory dir))
         (shown nil)
         (default-directory temporary-file-directory))
    (unwind-protect
        (cl-letf (((symbol-function 'nixos--magit-available-p)
                   (lambda () t))
                  ((symbol-function 'magit-show-commit)
                   (lambda (rev &rest _)
                     (setq shown (list rev default-directory)))))
          (list-value-visit commit)
          (should (equal (car shown) "f00d"))
          (should (equal (cadr shown) (file-name-as-directory dir))))
      (delete-directory dir t)))
  (let ((opened nil))
    (cl-letf (((symbol-function 'browse-url)
               (lambda (url) (setq opened url))))
      (list-value-visit
       (nixos-commit-create
        :revision "f00d"
        :url "https://example.com/owner/repo/commit/f00d")))
    (should (equal opened
                   "https://example.com/owner/repo/commit/f00d")))
  (should-error (list-value-visit (nixos-commit-create :revision "f00d"))
                :type 'user-error))

(ert-deftest nixos-commit-section-needs-a-local-directory ()
  "A commit with a local directory becomes a `commit' section."
  (let* ((dir (make-temp-file "nixos-commit-" t))
         (commit (nixos-commit-create :revision "f00d" :directory dir)))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'nixos--magit-available-p)
                     (lambda () t)))
            (should (equal (list-value-section commit)
                           '(commit . "f00d"))))
          (cl-letf (((symbol-function 'nixos--magit-available-p)
                     (lambda () nil)))
            (should-not (list-value-section commit))))
      (delete-directory dir t)))
  (cl-letf (((symbol-function 'nixos--magit-available-p) (lambda () t)))
    (should-not (list-value-section
                 (nixos-commit-create
                  :revision "f00d"
                  :url "https://example.com/owner/repo/commit/f00d")))))

(ert-deftest nixos-reference-value-shortens-under-the-real-value ()
  "A reference value shortens in text and keeps the real value."
  (cl-letf (((symbol-function 'buffer-url-pretty-print)
             (lambda (url) (string-remove-prefix "https://" url)))
            ((symbol-function 'tired-shorten-path)
             #'file-name-nondirectory))
    (let* ((url (nixos--reference-value "https://example.com/x"))
           (url-text (list-value-text url)))
      (should (equal url-text "example.com/x"))
      (should (eq url (get-text-property 0 'list-value url-text))))
    (let* ((path (nixos--reference-value "/nix/store/abc-htop"))
           (path-text (list-value-text path)))
      (should (equal path-text "abc-htop"))
      (should (list-path-p (get-text-property 0 'list-value path-text))))))

(ert-deftest nixos-position-value-splits-line-and-column ()
  "A source position becomes a list-path with its line and column."
  (let ((position (nixos--position-value
                   "/nix/store/abc-source/pkg/default.nix:12:3")))
    (should (list-path-p position))
    (should (equal (list-path-path position)
                   "/nix/store/abc-source/pkg/default.nix"))
    (should (= (list-path-line position) 12))
    (should (= (list-path-column position) 3)))
  (should (equal (nixos--position-file
                  "/nix/store/abc-source/pkg/default.nix:12:3")
                 "/nix/store/abc-source/pkg/default.nix"))
  (should-not (nixos--position-value nil)))

(ert-deftest nixos-package-position-is-a-typed-path ()
  "The Position field is a list-path with its line and column."
  (let* ((meta (make-hash-table :test 'equal))
         (details (nixos-test--package-details
                   (list (cons 'meta meta)
                         (cons 'position "/src/pkg/package.nix:88"))))
         (position (cdr (assoc "Position" details))))
    (should (list-path-p position))
    (should (equal (list-path-path position) "/src/pkg/package.nix"))
    (should (= (list-path-line position) 88))))

(ert-deftest nixos-browse-mode-provides-thing-at-point ()
  "`thing-at-point' reaches the real URL and the real path."
  (cl-letf (((symbol-function 'buffer-url-pretty-print)
             (lambda (url) (string-remove-prefix "https://" url)))
            ((symbol-function 'tired-shorten-path) #'file-name-nondirectory))
    (with-temp-buffer
      (insert "Homepage: "
              (list-value-text (nixos--reference-value "https://example.com/x"))
              "\nStore path: "
              (list-value-text
               (nixos--reference-value "/nix/store/abc-htop"))
              "\n")
      (nixos-browse-mode)
      (goto-char (point-min))
      (search-forward "example.com/x")
      (goto-char (match-beginning 0))
      (should (equal (thing-at-point 'url) "https://example.com/x"))
      (search-forward "abc-htop")
      (goto-char (match-beginning 0))
      (should (equal (thing-at-point 'filename) "/nix/store/abc-htop")))))

(ert-deftest nixos-embark-target-file-finder ()
  "The finder targets the real path, and stays quiet on plain text."
  (cl-letf (((symbol-function 'tired-shorten-path) #'file-name-nondirectory))
    (with-temp-buffer
      (insert (list-value-text
               (nixos--reference-value "/nix/store/abc-htop")))
      (goto-char (point-min))
      (let ((target (nixos--embark-target-file-at-point)))
        (should (eq (car target) 'file))
        (should (equal (cadr target) "/nix/store/abc-htop"))
        (should (equal (cddr target) (cons (point-min) (point-max)))))))
  (with-temp-buffer
    (insert "plain text")
    (goto-char (point-min))
    (should-not (nixos--embark-target-file-at-point))))

(ert-deftest nixos-embark-target-url-finder ()
  "The finder covers the whole shortened label, from any point in it."
  (cl-letf (((symbol-function 'buffer-url-pretty-print)
             (lambda (_url) "gh:/nixos/nixpkgs")))
    (with-temp-buffer
      (insert (list-value-text
               (nixos--reference-value "https://github.com/nixos/nixpkgs")))
      (let ((bounds (cons (point-min) (point-max))))
        (dotimes (offset (- (point-max) (point-min)))
          (goto-char (+ (point-min) offset))
          (let ((target (nixos--embark-target-url-at-point)))
            (should (eq (car target) 'url))
            (should (equal (cadr target)
                           "https://github.com/nixos/nixpkgs"))
            (should (equal (cddr target) bounds)))))))
  (with-temp-buffer
    (insert "plain text")
    (goto-char (point-min))
    (should-not (nixos--embark-target-url-at-point))))

(ert-deftest nixos-detail-homepage-is-a-linked-url ()
  "The Homepage field is a typed URL that browses under its label."
  (let ((meta (make-hash-table :test 'equal))
        (browsed nil))
    (puthash "homepage" "https://example.com/x" meta)
    (let* ((details (nixos-test--package-details
                     (list (cons 'meta meta))))
           (home (cdr (assoc "Homepage" details))))
      (should (eq (type-of home) 'url))
      (cl-letf (((symbol-function 'buffer-url-pretty-print)
                 (lambda (url) (string-remove-prefix "https://" url)))
                ((symbol-function 'browse-url)
                 (lambda (url) (setq browsed url))))
        (let ((text (list-value-text home)))
          (should (equal text "example.com/x"))
          (should (eq home (get-text-property 0 'list-value text)))
          (list-value-visit home)
          (should (equal browsed "https://example.com/x")))))))

(ert-deftest nixos-display-package-shortens-store-paths ()
  "A shortened store path shows in the body, and the real path stays.
Tired is optional, so a stub stands in for `tired-shorten-path'."
  (let ((meta (make-hash-table :test 'equal))
        (dep (make-hash-table :test 'equal))
        (browse-buf nil))
    (puthash "name" "htop" meta)
    (puthash "version" "3.0" meta)
    (puthash "name" "ncurses" dep)
    (puthash "storePath" "/nix/store/abc-glibc" dep)
    (let ((info (list (cons 'meta meta)
                      (cons 'outPath "/nix/store/abc-htop")
                      (cons 'buildInputs (vector dep)))))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action)
                   (setq browse-buf buf)
                   (set-buffer buf)))
                ((symbol-function 'tired-shorten-path)
                 (lambda (path) (string-remove-prefix "/nix/store/abc-" path))))
        (nixos--display-package (nixos-package-from-info "htop" info))
        (with-current-buffer browse-buf
          (should (string-match-p "Store path: +htop" (buffer-string)))
          (should (string-match-p "glibc" (buffer-string)))
          (should-not (string-match-p "/nix/store/" (buffer-string)))
          (should (equal nixos--browse-out-path "/nix/store/abc-htop")))
        (kill-buffer browse-buf)))))

(ert-deftest nixos-package-name-sits-flush-against-the-fields ()
  "The package name field takes no blank line before the next field."
  (let ((meta (make-hash-table :test 'equal))
        (browse-buf nil))
    (puthash "version" "3.0" meta)
    (let ((info (list (cons 'meta meta)
                      (cons 'outPath "/nix/store/abc-htop"))))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional _action)
                   (setq browse-buf buf)
                   (set-buffer buf))))
        (nixos--display-package (nixos-package-from-info "htop" info))
        (with-current-buffer browse-buf
          (should (string-match-p "Name: +htop\nStore path: "
                                  (buffer-string))))
        (kill-buffer browse-buf)))))

(ert-deftest nixos-flake-metadata-shortens-the-source-path ()
  "The Path field shortens, and the metadata keeps the real path."
  (let ((meta (make-hash-table :test 'equal)))
    (puthash "path" "/nix/store/abc-source" meta)
    (cl-letf (((symbol-function 'tired-shorten-path)
               (lambda (path) (string-remove-prefix "/nix/store/abc-" path))))
      (let* ((details (nixos--flake-metadata-details meta))
             (path (cdr (assoc "Path" details))))
        (should (list-path-p path))
        (should (equal (list-value-text path) "source"))))
    (should (equal (gethash "path" meta) "/nix/store/abc-source"))))

(ert-deftest nixos-flake-input-source ()
  "A node names its source from `locked', from `original', or neither.
A local source shortens for display and the node keeps the URL.  A
flake.lock keeps a node's locked branch sparse, so the original is
the only place that names the source, and a locked branch without a
URL leaves the original URL in charge."
  (let ((shorten (lambda (path) (string-remove-prefix "/nix/store/abc-" path)))
        (url "file:///nix/store/abc-source"))
    (cl-letf (((symbol-function 'tired-shorten-path) shorten))
      (let ((node (make-hash-table :test 'equal))
            (locked (make-hash-table :test 'equal)))
        (puthash "type" "path" locked)
        (puthash "url" url locked)
        (puthash "locked" locked node)
        (should (equal (nixos--flake-input-source node) "source"))
        (should (equal (gethash "url" locked) url)))
      (let ((node (make-hash-table :test 'equal))
            (orig (make-hash-table :test 'equal)))
        (puthash "type" "path" orig)
        (puthash "url" url orig)
        (puthash "original" orig node)
        (should (equal (nixos--flake-input-source node) "source")))
      (let ((node (make-hash-table :test 'equal))
            (locked (make-hash-table :test 'equal))
            (orig (make-hash-table :test 'equal)))
        (puthash "type" "path" locked)
        (puthash "type" "path" orig)
        (puthash "url" url orig)
        (puthash "locked" locked node)
        (puthash "original" orig node)
        (should (equal (nixos--flake-input-source node) "source"))))))

(ert-deftest nixos-bookmark-url ()
  "Bookmark records for URL packages include the URL state."
  (let ((meta-ht (make-hash-table :test 'equal)))
    (puthash "description" "url-pkg" meta-ht)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (set-buffer buf)))
              ((symbol-function 'nixos--call-nix-url-expr)
               (lambda (_url)
                 (let ((vec (vector meta-ht "/nix/store/u" "3.0" '[] '[] "urlpkg" nil)))
                   (nixos--parse-package-result vec)))))
      (nixos-package-url "https://example.com/bkmk.tar.gz")
      (let ((rec (nixos--bookmark-make-record)))
        (should (eq (alist-get 'type rec) 'package))
        (should (equal (alist-get 'name rec) "urlpkg"))
        (should (eq (alist-get 'handler rec) 'nixos--bookmark-jump))
        (should (equal (alist-get 'source rec)
                       '(url . "https://example.com/bkmk.tar.gz"))))
      (kill-buffer))))

(ert-deftest nixos-bookmark-jump-url ()
  "`nixos--bookmark-jump' calls `nixos-package-url' for URL bookmarks."
  (let ((called-url nil))
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (set-buffer buf)))
              ((symbol-function 'nixos-package-url)
               (lambda (url) (setq called-url url))))
      (nixos--bookmark-jump '((type . package)
                              (name . "somepkg")
                              (source . (url . "https://example.com/from-bookmark.tar.gz"))))
      (should (equal called-url "https://example.com/from-bookmark.tar.gz")))))

(ert-deftest nixos-package-url-fallback-name ()
  "`nixos-package-url' uses the URL basename when pname is absent."
  (let ((displayed nil)
        (meta-ht (make-hash-table :test 'equal)))
    (puthash "description" "No pname" meta-ht)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (setq displayed buf) (set-buffer buf)))
              ((symbol-function 'nixos--call-nix-url-expr)
               (lambda (_url)
                 (let ((vec (vector meta-ht "/nix/store/nm" "1.2" '[] '[] :json-false nil)))
                   (nixos--parse-package-result vec)))))
      (nixos-package-url "https://example.com/my-package.tar.gz")
      (should displayed)
      (with-current-buffer displayed
        ;; Fallback to URL basename (without extension)
        (should (string-match-p "my-package" (buffer-string)))
        (should (equal nixos--browse-name "my-package")))
      (kill-buffer displayed))))


;;; Org link tests

(ert-deftest nixos-org-package-open ()
  "`nixos-org-package-open' dispatches a name, a URL and a local path."
  (let ((called nil))
    (cl-letf (((symbol-function 'nixos-package)
               (lambda (name) (setq called (cons 'package name))))
              ((symbol-function 'nixos-package-url)
               (lambda (url) (setq called (cons 'url url))))
              ((symbol-function 'nixos-package-local)
               (lambda () (setq called 'local))))
      (nixos-org-package-open "htop")
      (should (equal called '(package . "htop")))
      (nixos-org-package-open "https://example.com/pkg.tar.gz")
      (should (equal called '(url . "https://example.com/pkg.tar.gz")))
      (nixos-org-package-open "~/my-project/")
      (should (eq called 'local)))))

(ert-deftest nixos-org-option-open ()
  "`nixos-org-option-open' hands the path to `nixos-option'."
  (let ((called nil))
    (cl-letf (((symbol-function 'nixos-option)
               (lambda (name) (setq called name))))
      (nixos-org-option-open "programs.htop.enable")
      (should (equal called "programs.htop.enable")))))

(ert-deftest nixos-org-link-export-html ()
  "Every NixOS link exports an HTML link to its own search table."
  (let ((package (nixos-org-package-export "htop" "htop" 'html nil))
        (package-search (nixos-org-package-search-export
                         "htop" "htop" 'html nil))
        (option (nixos-org-option-export
                 "services.foo.enable" nil 'html nil))
        (option-search (nixos-org-option-search-export
                        "services.foo" "htop" 'html nil)))
    (should (string-match-p "search.nixos.org/packages" package))
    (should (string-match-p "htop" package))
    (should (string-match-p "search.nixos.org/packages" package-search))
    (should (string-match-p "htop" package-search))
    (should (string-match-p "search.nixos.org/options" option))
    (should (string-match-p "services.foo.enable" option))
    (should (string-match-p "search.nixos.org/options" option-search))
    (should (string-match-p "services.foo" option-search))))

(ert-deftest nixos-org-link-export-plain ()
  "Every NixOS link falls back to its path for an unknown backend."
  (should (equal (nixos-org-package-export "htop" nil 'ascii nil) "htop"))
  (should (equal (nixos-org-package-search-export "htop" nil 'ascii nil)
                 "htop"))
  (should (equal (nixos-org-option-export "htop" nil 'ascii nil) "htop"))
  (should (equal (nixos-org-option-search-export "htop" nil 'ascii nil)
                 "htop")))


;;; Org package-search link tests

(ert-deftest nixos-org-package-search-open-filters ()
  "`nixos-org-package-search-open' filters packages by substring."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :version "3.0" :description "viewer")
       '("legacyPackages.x86_64-linux.neovim"
         :pname "neovim" :version "0.10" :description "editor")
       '("legacyPackages.x86_64-linux.python3Packages.neovim"
         :pname "python-neovim" :version "0.5" :description "client"))
    (let ((called nil) (called-prefix nil))
      (cl-letf (((symbol-function 'nixos-browse-packages)
                 (lambda (names &optional prefix)
                   (setq called names called-prefix prefix))))
        (nixos-org-package-search-open "neovim")
        (should (= (length called) 2))
        (should (member "neovim" called))
        (should (member "python3Packages.neovim" called))
        (should-not (member "htop" called))
        (should (equal called-prefix "neovim"))))))

(ert-deftest nixos-org-package-search-open-no-match ()
  "`nixos-org-package-search-open' signals when nothing matches.
An empty name list means no filter, so the command would list every
package under a buffer name that claims a search."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :version "3.0" :description "viewer"))
    (let ((called nil))
      (cl-letf (((symbol-function 'nixos-browse-packages)
                 (lambda (&rest _ignored) (setq called t))))
        (should-error (nixos-org-package-search-open "zzznotfound")
                      :type 'user-error)
        (should-not called)))))

(ert-deftest nixos-org-package-search-export-html-escapes-the-target ()
  "A link target that stands in for a description is escaped for HTML."
  (should (string-match-p
           ">a_b &amp; &lt;c&gt;</a>"
           (nixos-org-package-search-export "a_b & <c>" nil 'html nil))))

(ert-deftest nixos-org-package-search-export-latex-escapes-the-target ()
  "A link target that stands in for a description is escaped for LaTeX."
  (let ((result (nixos-org-package-search-export "a_b & c" nil 'latex nil)))
    (should (string-search "}{a\\_b \\& c}" result))))

(ert-deftest nixos-org-package-search-export-keeps-a-description-verbatim ()
  "Org transcodes a description already, so the exporter keeps it."
  (should (string-match-p
           ">A &amp; B</a>"
           (nixos-org-package-search-export "x" "A &amp; B" 'html nil))))


;;; Org option-search link tests

(ert-deftest nixos-org-option-search-open-filters ()
  "`nixos-org-option-search-open' filters options by substring."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.htop.enable" :type "boolean" :description "Htop")
       '("programs.htop.enable" :type "boolean" :description "Htop")
       '("services.foo.enable" :type "boolean" :description "Foo"))
    (let ((called nil) (called-prefix nil))
      (cl-letf (((symbol-function 'nixos-browse-options)
                 (lambda (names &optional prefix)
                   (setq called names called-prefix prefix))))
        (nixos-org-option-search-open "htop")
        (should (= (length called) 2))
        (should (member "services.htop.enable" called))
        (should (member "programs.htop.enable" called))
        (should-not (member "services.foo.enable" called))
        (should (equal called-prefix "htop"))))))

(ert-deftest nixos-org-option-search-open-no-match ()
  "`nixos-org-option-search-open' signals when nothing matches.
An empty name list means no filter, so the command would list every
option under a buffer name that claims a search."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.htop.enable" :type "boolean" :description "Htop"))
    (let ((called nil))
      (cl-letf (((symbol-function 'nixos-browse-options)
                 (lambda (&rest _ignored) (setq called t))))
        (should-error (nixos-org-option-search-open "zzznotfound")
                      :type 'user-error)
        (should-not called)))))


;;; Table bookmark tests

(ert-deftest nixos-browse-table-bookmark-make-record-options ()
  "Table bookmark record for options with search term."
  (with-temp-buffer
    (nixos-browse-options-mode)
    (setq-local nixos--browse-name-prefix "htop")
    (setq-local list-mode--sort-key (cons "Type" t))
    (let ((rec (nixos--browse-table-bookmark-make-record)))
      (should (stringp (car rec)))
      (should (string-match-p "htop" (car rec)))
      (should (eq (alist-get 'type rec) 'option))
      (should-not (alist-get 'name-list rec))
      (should (equal (alist-get 'name-prefix rec) "htop"))
      (should (equal (alist-get 'sort-key rec) '("Type" . t)))
      (should (eq (alist-get 'handler rec) 'nixos--bookmark-jump)))))

(ert-deftest nixos-browse-table-bookmark-restore-state ()
  "A table bookmark restores its sort key, or leaves the default alone.
A bookmark taken without a sort reopens without one, and a sort key
that names no sortable column is ignored."
  (let ((nixos-option-groups nil))
    (with-temp-buffer
      (nixos-browse-options-mode)
      (nixos--browse-table-restore-state
       '((sort-key . ("Type" . t))))
      (should (equal (list-mode-sort-key) '("Type" . t))))
    (with-temp-buffer
      (nixos-browse-options-mode)
      (nixos--browse-table-restore-state '((sort-key)))
      (should-not (list-mode-sort-key)))
    (with-temp-buffer
      (nixos-browse-options-mode)
      (let ((sort-key (list-mode-sort-key)))
        (nixos--browse-table-restore-state
         '((sort-key . ("Gone" . nil))))
        (should (equal (list-mode-sort-key) sort-key))))))

(ert-deftest nixos-browse-table-bookmark-make-record-packages ()
  "Table bookmark record for packages without search term."
  (with-temp-buffer
    (nixos-browse-packages-mode)
    (setq-local nixos--browse-name-prefix nil)
    (let ((rec (nixos--browse-table-bookmark-make-record)))
      (should (string-match-p "all" (car rec)))
      (should (eq (alist-get 'type rec) 'package))
      (should-not (alist-get 'name-list rec))
      (should-not (alist-get 'name-prefix rec))
      (should (eq (alist-get 'handler rec) 'nixos--bookmark-jump)))))

(ert-deftest nixos-bookmark-jump-table-option ()
  "`nixos--bookmark-jump' calls `nixos-browse-options' for table bookmarks."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :type "boolean" :description "foo"))
    (let ((called-names nil) (called-prefix :sentinel))
      (cl-letf (((symbol-function 'switch-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf)))
                ((symbol-function 'nixos-browse-options)
                 (lambda (names &optional prefix)
                   (setq called-names names called-prefix prefix))))
        (nixos--bookmark-jump '((type . option)
                                (name-prefix . "foo")))
        (should (equal called-names '("services.foo.enable")))
        (should (equal called-prefix "foo"))))))

(ert-deftest nixos-bookmark-jump-table-no-match ()
  "A table bookmark whose prefix matches nothing signals.
An empty name list would open the whole table under a name that
claims a search."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :type "boolean" :description "foo"))
    (let ((called nil))
      (cl-letf (((symbol-function 'nixos-browse-options)
                 (lambda (&rest _ignored) (setq called t))))
        (should-error (nixos--bookmark-jump '((type . option)
                                              (name-prefix . "zzznotfound")))
                      :type 'user-error)
        (should-not called)))))

(ert-deftest nixos-bookmark-jump-table-unfiltered ()
  "A table bookmark without a prefix still opens the whole table."
  (nixos-test--with-packages
      (nixos-test--packages-hash
       '("legacyPackages.x86_64-linux.htop"
         :pname "htop" :version "3.0" :description "viewer"))
    (let ((called-names :sentinel)
          (called-prefix :sentinel))
      (cl-letf (((symbol-function 'nixos-browse-packages)
                 (lambda (names &optional prefix)
                   (setq called-names names called-prefix prefix))))
        (nixos--bookmark-jump '((type . package)
                                (name-prefix . nil)))
        (should-not called-names)
        (should-not called-prefix)))))

(ert-deftest nixos-bookmark-jump-table-restores-state ()
  "A table jump restores the saved sort key."
  (nixos-test--with-options
      (nixos-test--options-hash
       '("services.foo.enable" :type "boolean" :description "foo"))
    (let ((restored nil))
      (cl-letf (((symbol-function 'switch-to-buffer)
                 (lambda (buf &optional _action) (set-buffer buf)))
                ((symbol-function 'nixos-browse-options)
                 (lambda (&rest _ignored) nil))
                ((symbol-function 'nixos--browse-table-restore-state)
                 (lambda (bookmark) (setq restored bookmark))))
        (nixos--bookmark-jump '((type . option)
                                (name-prefix . nil)
                                (sort-key . ("Type" . t))))
        (should (equal (alist-get 'sort-key restored) '("Type" . t)))))))


;;; Flake support

(ert-deftest nixos-flake-leaf-p ()
  "`nixos--flake-leaf-p' identifies leaves carrying a type key."
  (let ((leaf (make-hash-table :test 'equal))
        (group (make-hash-table :test 'equal)))
    (puthash "type" "derivation" leaf)
    (puthash "packages" (make-hash-table :test 'equal) group)
    (should (nixos--flake-leaf-p leaf))
    (should-not (nixos--flake-leaf-p group))
    (should-not (nixos--flake-leaf-p nil))
    (should-not (nixos--flake-leaf-p "string"))))

(ert-deftest nixos-flake-flatten ()
  "`nixos--flake-flatten' walks nested attrsets to path-keyed leaves."
  (let* ((hello (make-hash-table :test 'equal))
         (pkg (make-hash-table :test 'equal))
         (sys (make-hash-table :test 'equal))
         (foo (make-hash-table :test 'equal))
         (apps-sys (make-hash-table :test 'equal))
         (apps (make-hash-table :test 'equal))
         (machine (make-hash-table :test 'equal))
         (nixos (make-hash-table :test 'equal))
         (minimal (make-hash-table :test 'equal))
         (templates (make-hash-table :test 'equal))
         (json (make-hash-table :test 'equal)))
    (puthash "type" "derivation" hello)
    (puthash "name" "hello-2.12" hello)
    (puthash "description" "greeting" hello)
    (puthash "hello" hello pkg)
    (puthash "x86_64-linux" pkg sys)
    (puthash "packages" sys json)
    (puthash "type" "app" foo)
    (puthash "foo" foo apps-sys)
    (puthash "x86_64-linux" apps-sys apps)
    (puthash "apps" apps json)
    (puthash "type" "nixos-configuration" machine)
    (puthash "machine" machine nixos)
    (puthash "nixosConfigurations" nixos json)
    (puthash "type" "template" minimal)
    (puthash "description" "minimal" minimal)
    (puthash "minimal" minimal templates)
    (puthash "templates" templates json)
    (let ((table (nixos--flake-flatten json)))
      (should (hash-table-p table))
      (should (gethash "packages.x86_64-linux.hello" table))
      (should (gethash "apps.x86_64-linux.foo" table))
      (should (gethash "nixosConfigurations.machine" table))
      (should (gethash "templates.minimal" table))
      (let ((leaf (gethash "packages.x86_64-linux.hello" table)))
        (should (nixos-flake-node-p leaf))
        (let ((type (nixos-flake-node-type leaf)))
          (should (nixos-flake-type-p type))
          (should (equal (nixos-flake-type-name type) "derivation")))
        (should (equal (nixos-flake-node-name leaf) "hello-2.12")))
      ;; Non-leaf grouping nodes are not leaves.
      (should-not (gethash "packages" table))
      (should-not (gethash "packages.x86_64-linux" table)))))

(ert-deftest nixos-flake-type-text-paints-builtin ()
  "A flake type prints its Nix-chosen name in the builtin face."
  (let* ((type (nixos--flake-type-from-json "derivation"))
         (text (list-value-text type)))
    (should (nixos-flake-type-p type))
    (should (equal "derivation" (substring-no-properties text)))
    (should (eq 'font-lock-builtin-face
                (get-text-property 0 'face text)))
    (should (eq type (get-text-property 0 'list-value text)))
    (should-not (nixos--flake-type-from-json nil))))

(ert-deftest nixos-flake-display ()
  "`nixos--display-flake' renders type, path, name, description, flake ref."
  (let* ((data (make-hash-table :test 'equal))
         (displayed nil))
    (puthash "type" "derivation" data)
    (puthash "name" "hello-2.12" data)
    (puthash "description" "A greeting program" data)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (setq displayed buf) (set-buffer buf))))
      (nixos--display-flake
       (nixos--flake-node-from-json "packages.x86_64-linux.hello" data "."))
      (should displayed)
      (should (buffer-live-p displayed))
      (with-current-buffer displayed
        (let ((content (buffer-string)))
          (should (string-match-p "Type:" content))
          (should (string-match-p "derivation" content))
          (should (string-match-p "Path:" content))
          (should (string-match-p "packages.x86_64-linux.hello" content))
          (should (string-match-p "Name:" content))
          (should (string-match-p "hello-2.12" content))
          (should (string-match-p "A greeting program" content))
          (should (string-match-p "Flake:" content))
          (goto-char (point-min))
          (should (search-forward "derivation" nil t))
          (should (eq 'font-lock-builtin-face
                      (get-text-property (match-beginning 0) 'font-lock-face)))
          ;; Browse metadata is set.
          (should (eq nixos--browse-type 'flake))
          (should (equal nixos--browse-name
                         "packages.x86_64-linux.hello"))
          (should (equal nixos--browse-flake-ref ".")))
        (kill-buffer displayed)))))

(ert-deftest nixos-flake-show-expands-tilde ()
  "`nixos--call-flake-show' expands a leading ~ in REF before nix sees it."
  (let ((nix-executable "nix")
        (refs nil))
    (cl-letf (((symbol-function 'call-process)
               (lambda (_program &optional _infile destination _display &rest args)
                 (push (car (last args)) refs)
                 (when (eq (car-safe destination) t)
                   (insert "{\"packages\":{\"x86_64-linux\":{\"hello\":{\"type\":\"derivation\"}}}}"))
                 0)))
      (nixos--call-flake-show "~/my-flake")
      (should (equal (car refs) (expand-file-name "~/my-flake"))))))

(ert-deftest nixos-flake-call-success ()
  "`nixos--call-flake-show' parses a successful flake show JSON."
  (let ((nix-executable "nix"))
    (cl-letf (((symbol-function 'call-process)
               (lambda (_program &optional _infile destination _display &rest _args)
                 (when (eq (car-safe destination) t)
                   (insert "{\"packages\":{\"x86_64-linux\":{\"hello\":{\"type\":\"derivation\"}}}}"))
                 0)))
      (let ((result (nixos--call-flake-show ".")))
        (should (consp result))
        (should (car result))
        (let ((json (car result)))
          (should (hash-table-p json))
          (should (gethash "packages" json)))))))

(ert-deftest nixos-flake-call-failure ()
  "`nixos--call-flake-show' returns (nil . STDERR) on failure."
  (let ((nix-executable "nix"))
    (cl-letf (((symbol-function 'call-process)
               (lambda (_program &optional _infile _destination _display &rest _args)
                 1)))
      (let ((result (nixos--call-flake-show ".")))
        (should (consp result))
        (should-not (car result))
        (should (stringp (cdr result)))))))

(ert-deftest nixos-system-reads-system-configuration ()
  "`nixos-system' maps the Emacs system configuration to a Nix name."
  (let ((system-configuration "x86_64-pc-linux-gnu"))
    (should (equal (nixos-system) "x86_64-linux")))
  (let ((system-configuration "aarch64-apple-darwin24.0.0"))
    (should (equal (nixos-system) "aarch64-darwin")))
  (let ((system-configuration "mips-weird-plan9"))
    (should-error (nixos-system) :type 'user-error)))

(ert-deftest nixos-flake-package-table-reads-paths-and-failures ()
  "The package table maps a failed package to nil."
  (let ((table (nixos--flake-package-table
                (nixos-test--flake-package-json
                 "hello" "/nix/store/aaaa-hello"
                 "tree" nil))))
    (should (hash-table-p table))
    (should (equal (gethash "hello" table) "/nix/store/aaaa-hello"))
    (should (hash-table-contains-p "tree" table))
    (should-not (gethash "tree" table)))
  (should (hash-table-p (nixos--flake-package-table nil))))

(ert-deftest nixos-flake-package-paths-asks-for-the-system ()
  "The caller names the flake, the system and the expression."
  (let ((args nil))
    (cl-letf (((symbol-function 'nixos--call-nix-json)
               (lambda (arguments)
                 (setq args arguments)
                 (cons (nixos-test--flake-package-json
                        "hello" "/nix/store/aaaa-hello")
                       ""))))
      (let ((result (nixos-flake-package-paths "/tmp/flake" "aarch64-linux")))
        (should (member "/tmp/flake#packages.aarch64-linux" args))
        (should (member "--apply" args))
        (should (equal (car (last args)) nixos--flake-package-paths-expr))
        (should (gethash "hello" (car result)))
        (should (equal (cdr result) ""))))))

(ert-deftest nixos-flake-package-paths-wraps-a-whole-flake-failure ()
  "A flake without packages answers an empty table and the stderr."
  (cl-letf (((symbol-function 'nixos--call-nix-json)
             (lambda (_arguments) (cons nil "error: no packages\n"))))
    (let ((result (nixos-flake-package-paths "/tmp/flake" "x86_64-linux")))
      (should (hash-table-p (car result)))
      (should (= 0 (hash-table-count (car result))))
      (should (equal (cdr result) "error: no packages\n")))))

(ert-deftest nixos-call-nix-json-reports-unreadable-output ()
  "A zero exit with no JSON answers (nil . STDERR) instead of signalling."
  (let ((nix-executable "echo"))
    (let ((result (nixos--call-nix-json '("hello"))))
      (should (consp result))
      (should-not (car result))
      (should (string-match-p "Cannot read the JSON output" (cdr result))))))

(ert-deftest nixos-bookmark-jump-detail-flake ()
  "`nixos--bookmark-jump' detail flake re-displays the cached node."
  (let* ((data (make-hash-table :test 'equal))
         (nixos--flake-cache (let ((tbl (make-hash-table :test 'equal)))
                               (puthash "apps.x86_64-linux.foo"
                                        (nixos--flake-node-from-json
                                         "apps.x86_64-linux.foo" data)
                                        tbl)
                               tbl))
         (displayed nil))
    (puthash "type" "app" data)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (setq displayed buf) (set-buffer buf))))
      (nixos--bookmark-jump '((type . flake)
                              (name . "apps.x86_64-linux.foo")
                              (source . "myflakedir")))
      (should displayed)
      (with-current-buffer displayed
        (should (string-match-p "apps.x86_64-linux.foo" (buffer-string))))
      (kill-buffer displayed))))

(ert-deftest nixos-bookmark-jump-detail-flake-uncached ()
  "A flake bookmark without a cached node reads the flake again."
  (let* ((nixos--flake-cache nil)
         (leaf (make-hash-table :test 'equal))
         (system (make-hash-table :test 'equal))
         (packages (make-hash-table :test 'equal))
         (json (make-hash-table :test 'equal))
         (displayed nil))
    (puthash "type" "derivation" leaf)
    (puthash "hello" leaf system)
    (puthash "x86_64-linux" system packages)
    (puthash "packages" packages json)
    (cl-letf (((symbol-function 'nixos--call-flake-show)
               (lambda (_ref) (cons json "")))
              ((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action)
                 (setq displayed buf)
                 (set-buffer buf))))
      (nixos--bookmark-jump '((type . flake)
                              (name . "packages.x86_64-linux.hello")
                              (source . "myflakedir")))
      (should displayed)
      (with-current-buffer displayed
        (should (string-match-p "packages.x86_64-linux.hello"
                                (buffer-string))))
      (kill-buffer displayed)
      ;; A node that the flake does not carry signals.
      (should-error (nixos--bookmark-jump '((type . flake)
                                            (name . "packages.x86_64-linux.gone")))
                    :type 'user-error)
      (should-error (nixos--bookmark-jump '((type . nonsense)))
                    :type 'user-error)
      (should-error (nixos--bookmark-jump '((type . nonsense)
                                            (name-prefix . "x")))
                    :type 'user-error))))

(ert-deftest nixos-project-flake-ref ()
  "`nixos--project-flake-ref' returns the project root when it is a flake."
  (let* ((dir (make-temp-file "nixos-proj-" t))
         (projects (list (list dir nil))))
    (unwind-protect
        (progn
          (write-region "" nil (expand-file-name "flake.nix" dir))
          (cl-letf (((symbol-function 'project-current)
                     (lambda (_) (car projects)))
                    ((symbol-function 'project-root)
                     (lambda (pr) (car pr))))
            (should (equal (nixos--project-flake-ref)
                           (expand-file-name dir))))
          (delete-file (expand-file-name "flake.nix" dir))
          (cl-letf (((symbol-function 'project-current)
                     (lambda (_) (car projects)))
                    ((symbol-function 'project-root)
                     (lambda (pr) (car pr))))
            (should-not (nixos--project-flake-ref))))
      (delete-directory dir t))))

(ert-deftest nixos-flake-metadata-details ()
  "`nixos--flake-metadata-details' extracts human-meaningful fields."
  (let* ((meta (make-hash-table :test 'equal))
         (locks (make-hash-table :test 'equal))
         (nodes (make-hash-table :test 'equal))
         (mk (lambda (type &rest kvs)
              (let ((n (make-hash-table :test 'equal))
                    (lk (make-hash-table :test 'equal))
                    (og (make-hash-table :test 'equal)))
                (puthash "type" type lk)
                (puthash "type" type og)
                (while kvs
                  (puthash (car kvs) (cadr kvs) lk)
                  (setq kvs (cddr kvs)))
                (puthash "locked" lk n)
                (puthash "original" og n)
                n)))
         (root-i (make-hash-table :test 'equal))
         (root (funcall mk "git"))
         (crane (funcall mk "github" "owner" "ipetkov" "repo" "crane" "rev" "abc"))
         (nixpkgs (funcall mk "github" "owner" "NixOS" "repo" "nixpkgs" "rev" "def")))
    (puthash "inputs" root-i root)
    (puthash "crane" "crane" root-i)
    (puthash "nixpkgs" "nixpkgs" root-i)
    (puthash "root" root nodes)
    (puthash "crane" crane nodes)
    (puthash "nixpkgs" nixpkgs nodes)
    (puthash "root" "root" locks)
    (puthash "nodes" nodes locks)
    (puthash "description" "A demo flake" meta)
    (puthash "path" "/nix/store/abc-source" meta)
    (puthash "revision" "f00d" meta)
    (puthash "lastModified" 1788640836 meta)
    (puthash "locks" locks meta)
    (let ((details (nixos--flake-metadata-details meta)))
      (should (equal (cdr (assoc "Description" details)) "A demo flake"))
      (let ((path (cdr (assoc "Path" details))))
        (should (list-path-p path))
        (should (equal (list-path-path path) "/nix/store/abc-source"))
        (should (eq (get-text-property 0 'face (list-value-text path))
                    'list-value-directory)))
      (let ((revision (cdr (assoc "Revision" details))))
        (should (nixos-commit-p revision))
        (should (equal (nixos-commit-revision revision) "f00d"))
        (let ((text (list-value-text revision)))
          (should (equal text "f00d"))
          (should (eq revision (get-text-property 0 'list-value text)))
          (should (eq (get-text-property 0 'face text) 'nixos-revision))))
      ;; The date value carries the date face of this package.
      (should (eq (get-text-property
                   0 'face
                   (list-value-text (cdr (assoc "Last modified" details))))
                  'nixos-date))
      ;; The input tree folds, so it carries no field of its own.
      (should-not (assoc "Inputs" details)))))

(ert-deftest nixos-flake-inputs-tree ()
  "`nixos--flake-inputs' returns a tree of lock nodes.
A node that follows another input keeps no children, and an input
that names a node carries that node's source."
  (let* ((meta (make-hash-table :test 'equal))
         (locks (make-hash-table :test 'equal))
         (nodes (make-hash-table :test 'equal))
         (root (make-hash-table :test 'equal))
         (root-inputs (make-hash-table :test 'equal))
         (crane (make-hash-table :test 'equal))
         (crane-locked (make-hash-table :test 'equal))
         (nixpkgs (make-hash-table :test 'equal))
         (nixpkgs-locked (make-hash-table :test 'equal))
         (nixpkgs-inputs (make-hash-table :test 'equal)))
    (puthash "type" "github" crane-locked)
    (puthash "owner" "ipetkov" crane-locked)
    (puthash "repo" "crane" crane-locked)
    (puthash "rev" "abc" crane-locked)
    (puthash "locked" crane-locked crane)
    (puthash "type" "github" nixpkgs-locked)
    (puthash "owner" "NixOS" nixpkgs-locked)
    (puthash "repo" "nixpkgs" nixpkgs-locked)
    (puthash "rev" "def" nixpkgs-locked)
    (puthash "locked" nixpkgs-locked nixpkgs)
    (puthash "inputs" nixpkgs-inputs nixpkgs)
    (puthash "flake-utils" (vector "flake-utils") nixpkgs-inputs)
    (puthash "crane" "crane" root-inputs)
    (puthash "nixpkgs" "nixpkgs" root-inputs)
    (puthash "inputs" root-inputs root)
    (puthash "root" root nodes)
    (puthash "crane" crane nodes)
    (puthash "nixpkgs" nixpkgs nodes)
    (puthash "root" "root" locks)
    (puthash "nodes" nodes locks)
    (puthash "locks" locks meta)
    (let ((tree (nixos--flake-inputs meta)))
      (should (equal (mapcar #'car tree) '("crane" "nixpkgs")))
      (should (equal (car tree)
                     '("crane" "https://github.com/ipetkov/crane/tree/abc")))
      (let ((nixpkgs-node (cadr tree)))
        (should (equal (cadr nixpkgs-node)
                       "https://github.com/NixOS/nixpkgs/tree/def"))
        (should (equal (cddr nixpkgs-node)
                       '(("flake-utils" follows "flake-utils"))))))))

(ert-deftest nixos-flake-input-tree-keeps-every-follows-component ()
  "A follows entry names its whole path, not its first component."
  (let* ((nodes (make-hash-table :test 'equal))
         (root (make-hash-table :test 'equal))
         (inputs (make-hash-table :test 'equal)))
    (puthash "systems" (vector "outer" "inner") inputs)
    (puthash "inputs" inputs root)
    (puthash "root" root nodes)
    (should (equal (nixos--flake-input-tree nodes "root")
                   '(("systems" follows "outer/inner"))))))

(ert-deftest nixos-flake-input-details-tree ()
  "The input detail map keeps top-level keys flush and indents children."
  (let* ((tree '(("common" "https://example.com/common")
                 ("flake-parts" "https://example.com/flake-parts"
                  ("nixpkgs-lib" "https://example.com/lib"))
                 ("treefmt-nix" "https://example.com/treefmt"
                  ("nixpkgs" follows "nixpkgs"))))
         (details (nixos--flake-input-details tree))
         (common (assoc "common: https://example.com/common" details))
         (parts (assoc "flake-parts: https://example.com/flake-parts" details))
         (treefmt (assoc "treefmt-nix: https://example.com/treefmt" details))
         (follows (assoc "  nixpkgs follows input 'nixpkgs'" (cdr treefmt))))
    (should (= (length details) 3))
    (should common)
    (should-not (cdr common))
    (should parts)
    (should (equal (mapcar #'car (cdr parts))
                   '("  nixpkgs-lib: https://example.com/lib")))
    (should follows)
    (should-not (cdr follows))))

(ert-deftest nixos-display-flake-overview ()
  "`nixos--display-flake-overview' lists outputs and flake metadata."
  (let* ((cache (make-hash-table :test 'equal))
         (node (make-hash-table :test 'equal))
         (meta (make-hash-table :test 'equal))
         (locks (make-hash-table :test 'equal))
         (nodes (make-hash-table :test 'equal))
         (root (make-hash-table :test 'equal))
         (inputs (make-hash-table :test 'equal))
         (crane (make-hash-table :test 'equal))
         (locked (make-hash-table :test 'equal))
         (displayed nil))
    (puthash "type" "derivation" node)
    (puthash "description" "A greeting program" node)
    (puthash "packages.x86_64-linux.hello"
             (nixos--flake-node-from-json
              "packages.x86_64-linux.hello" node "/tmp/ref")
             cache)
    (puthash "description" "A demo flake" meta)
    (puthash "type" "github" locked)
    (puthash "owner" "ipetkov" locked)
    (puthash "repo" "crane" locked)
    (puthash "rev" "abc" locked)
    (puthash "locked" locked crane)
    (puthash "inputs" inputs root)
    (puthash "crane" "crane" inputs)
    (puthash "root" root nodes)
    (puthash "crane" crane nodes)
    (puthash "nodes" nodes locks)
    (puthash "root" "root" locks)
    (puthash "locks" locks meta)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (setq displayed buf) (set-buffer buf))))
      (nixos--display-flake-overview
       (nixos--make-flake-overview "/tmp/ref" cache meta))
      (should displayed)
      (with-current-buffer displayed
        (should (string-match-p "packages.x86_64-linux.hello"
                                (buffer-string)))
        (should (string-match-p "Flake:" (buffer-string)))
        (should (string-match-p "A demo flake" (buffer-string)))
        (let ((magit-section-show-child-count t))
          (list-detail-render)
          (should (string-match-p "^Outputs (1)$" (buffer-string)))
          (should-not (string-match-p "Outputs.*:" (buffer-string)))
          (should (string-match-p "^Inputs (1)$" (buffer-string)))
          (let ((inputs (nixos-test--section '("Inputs")))
                (outputs (nixos-test--section '("Outputs"))))
            (should inputs)
            (should (oref inputs content))
            (should (eq (get-text-property (oref inputs start) 'face)
                        'magit-section-heading))
            (should outputs)))
        (should (zerop list-detail-indent))
        (should (= nixos--flake-input-indent 2))
       (kill-buffer displayed)))))

(ert-deftest nixos-flake-overview-revision-is-a-commit-section ()
  "A locally resolvable revision renders as a Magit commit section."
  (skip-unless (nixos--magit-available-p))
  (let* ((dir (make-temp-file "nixos-flake-commit-" t))
         (meta (make-hash-table :test 'equal))
         (locked (make-hash-table :test 'equal))
         (cache (make-hash-table :test 'equal))
         (displayed nil))
    (unwind-protect
        (progn
          (puthash "revision" "f00d" meta)
          (puthash "type" "git" locked)
          (puthash "url" (concat "file://" dir) locked)
          (puthash "locked" locked meta)
          (cl-letf (((symbol-function 'pop-to-buffer)
                     (lambda (buf &optional _action)
                       (setq displayed buf)
                       (set-buffer buf))))
            (nixos--display-flake-overview
             (nixos--make-flake-overview dir cache meta)))
          (with-current-buffer displayed
            (goto-char (point-min))
            (search-forward "Revision:")
            (let ((section (magit-current-section)))
              (should (object-of-class-p section 'magit-commit-section))
              (should (eq (oref section type) 'commit))
              (should (equal (oref section value) "f00d"))
              (should (equal (magit-section-value-if 'commit) "f00d")))
            (should (member "Revision"
                            (mapcar #'car (nixos--browse-imenu-index)))))
          (kill-buffer displayed))
      (delete-directory dir t))))

(ert-deftest nixos-flake-overview-remote-revision-visits-the-forge ()
  "A remote revision stays a leaf and opens its forge commit URL."
  (let* ((meta (make-hash-table :test 'equal))
         (locked (make-hash-table :test 'equal))
         (cache (make-hash-table :test 'equal))
         (displayed nil)
         (opened nil))
    (puthash "revision" "f00d" meta)
    (puthash "type" "github" locked)
    (puthash "owner" "owner" locked)
    (puthash "repo" "repo" locked)
    (puthash "locked" locked meta)
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'pop-to-buffer)
                     (lambda (buf &optional _action)
                       (setq displayed buf)
                       (set-buffer buf))))
            (nixos--display-flake-overview
             (nixos--make-flake-overview "/tmp/ref" cache meta)))
          (with-current-buffer displayed
            (goto-char (point-min))
            (search-forward "Revision:")
            (should (equal (oref (magit-current-section) value)
                           '("Revision")))
            (search-forward "f00d")
            (goto-char (match-beginning 0))
            (cl-letf (((symbol-function 'browse-url)
                       (lambda (url) (setq opened url))))
              (nixos-flake-visit-output))
            (should (equal opened
                           "https://github.com/owner/repo/commit/f00d")))
          (kill-buffer displayed))
      (when (buffer-live-p displayed)
        (kill-buffer displayed)))))

(ert-deftest nixos-flake-overview-revert ()
  "`revert-buffer' reruns `nixos-flake' on the reference of the buffer.
`revert-buffer' calls `revert-buffer-function' with two arguments,
so the refresh must accept them."
  (let* ((cache (make-hash-table :test 'equal))
         (node (make-hash-table :test 'equal))
         (reverted nil)
         (displayed nil))
    (puthash "type" "derivation" node)
    (puthash "packages.x86_64-linux.hello"
             (nixos--flake-node-from-json
              "packages.x86_64-linux.hello" node "/tmp/ref")
             cache)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action) (setq displayed buf) (set-buffer buf)))
              ((symbol-function 'nixos-flake)
               (lambda (&optional ref) (setq reverted ref))))
      (nixos--display-flake-overview
       (nixos--make-flake-overview "/tmp/ref" cache nil))
      (with-current-buffer displayed
        (should (eq revert-buffer-function #'nixos--flake-overview-refresh))
        (revert-buffer)
        (should (equal reverted "/tmp/ref")))
      (kill-buffer displayed))))

(ert-deftest nixos-rendered-faces-survive-font-lock ()
  "A rendered detail buffer keeps every face after fontification.
`magit-section-mode' sets `font-lock-defaults', so `font-lock-mode'
turns on in an interactive session, and unfontification removes a
plain `face' property.  Each face must also name `font-lock-face'."
  (let* ((cache (make-hash-table :test 'equal))
         (node (make-hash-table :test 'equal))
         (meta (make-hash-table :test 'equal))
         (displayed nil))
    (puthash "type" "derivation" node)
    (puthash "description" "A greeting program" node)
    (puthash "packages.x86_64-linux.hello"
             (nixos--flake-node-from-json
              "packages.x86_64-linux.hello" node "/tmp/ref")
             cache)
    (puthash "lastModified" 1788640836 meta)
    (puthash "description" "A demo flake" meta)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buf &optional _action)
                 (setq displayed buf)
                 (set-buffer buf))))
      (nixos--display-flake-overview
       (nixos--make-flake-overview "/tmp/ref" cache meta)))
    (unwind-protect
        (with-current-buffer displayed
          (should font-lock-defaults)
          (font-lock-mode 1)
          (font-lock-ensure)
          (cl-labels ((paint (needle)
                        (goto-char (point-min))
                        (should (search-forward needle nil t))
                        (get-char-property (1- (point)) 'font-lock-face)))
            (should (eq (paint "Last modified:") 'list-detail-label))
            (should (eq (paint "A demo flake") 'nixos-description))
            (should (eq (paint "2026-") 'nixos-date))
            (should (eq (paint "Outputs") 'magit-section-heading))
            (should (eq (paint "derivation") 'font-lock-builtin-face))
            (should (eq (paint "A greeting program") 'nixos-description))
            (should (eq (paint "packages.x86_64-linux.hello") 'link))))
      (kill-buffer displayed))))

(ert-deftest nixos-detail-build-inputs-link-package-names ()
  "Build input names are list-link keys that browse the package."
  (let ((dep (make-hash-table :test 'equal))
        (opened nil))
    (puthash "name" "ncurses" dep)
    (puthash "storePath" "/nix/store/ncurses" dep)
    (let* ((details (nixos-test--package-details
                     (list (cons 'buildInputs (vector dep)))))
           (entry (car (cdr (assoc "Build Inputs" details))))
           (key (car entry))
           (link (get-text-property 0 'list-value key)))
      (should (list-link-p link))
      (should (list-path-p (cdr entry)))
      (cl-letf (((symbol-function 'nixos-package)
                 (lambda (name) (setq opened name))))
        (list-value-visit link))
      (should (equal opened "ncurses")))))

(ert-deftest nixos-flake-output-details-link-outputs ()
  "A flake output row links its name and value to the node buffer."
  (let ((cache (make-hash-table :test 'equal))
        (node (make-hash-table :test 'equal))
        (opened nil))
    (puthash "type" "derivation" node)
    (puthash "description" "A greeting program" node)
    (puthash "packages.x86_64-linux.hello"
             (nixos--flake-node-from-json
              "packages.x86_64-linux.hello" node ".")
             cache)
    (let* ((entry (car (nixos--flake-output-details cache ".")))
           (key (car entry))
           (value (cdr entry)))
      (should (list-link-p value))
      (should (string-match-p "derivation" (list-value-text value)))
      (should (string-match-p "A greeting program"
                              (list-value-text value)))
      (cl-letf (((symbol-function 'nixos--display-flake)
                 (lambda (node &optional ref)
                   (setq opened (list (nixos-flake-node-path node)
                                      node ref)))))
        (list-value-visit (get-text-property 0 'list-value key)))
      (should (equal (car opened) "packages.x86_64-linux.hello"))
      (should (equal (nth 2 opened) ".")))))

(ert-deftest nixos-detail-build-inputs-keep-duplicate-names-unique ()
  "Duplicate input names get unique keys, each with its own store path."
  (let ((first (make-hash-table :test 'equal))
        (second (make-hash-table :test 'equal)))
    (puthash "name" "dup" first)
    (puthash "storePath" "/nix/store/aaa-dup" first)
    (puthash "name" "dup" second)
    (puthash "storePath" "/nix/store/bbb-dup" second)
    (let* ((details (nixos-test--package-details
                     (list (cons 'buildInputs (vector first second)))))
           (inputs (cdr (assoc "Build Inputs" details))))
      (should (= (length inputs) 2))
      (should-not (equal (car (car inputs)) (car (cadr inputs))))
      (should (equal (list-path-path (cdr (car inputs)))
                     "/nix/store/aaa-dup"))
      (should (equal (list-path-path (cdr (cadr inputs)))
                     "/nix/store/bbb-dup"))
      (should (equal (substring-no-properties (car (cadr inputs)))
                     "dup (2)")))))

(ert-deftest nixos-flake-visit-output-visits-any-typed-value ()
  "Overview RET visits URL and path values as well as output links."
  (let ((opened nil))
    (cl-letf (((symbol-function 'browse-url)
               (lambda (url) (setq opened url))))
      (with-temp-buffer
        (insert (list-value-text
                 (nixos--url-value "https://example.com/x"))
                "\n")
        (goto-char (point-min))
        (nixos-flake-visit-output)
        (should (equal opened "https://example.com/x")))))
  (let ((opened nil))
    (cl-letf (((symbol-function 'find-file)
               (lambda (file) (setq opened file))))
      (with-temp-buffer
        (insert (list-value-text (list-path-create :path "/tmp/a")) "\n")
        (goto-char (point-min))
        (nixos-flake-visit-output)
        (should (equal opened "/tmp/a")))))
  (with-temp-buffer
    (insert "plain text\n")
    (goto-char (point-min))
    (should-error (nixos-flake-visit-output) :type 'user-error)))

(ert-deftest nixos-browse-command-modes ()
  "Detail and table commands name the modes they serve."
  (dolist (command '(nixos-browse-show-requisites
                     nixos-browse-copy-store-path
                     nixos-browse-search-url
                     nixos-browse-refresh
                     nixos-flake-visit-output
                     nixos--flake-overview-refresh))
    (should (equal (command-modes command) '(nixos-browse-mode))))
  (dolist (command '(nixos-browse-table-other-window
                     nixos-browse-table-other-window-mouse
                     nixos-browse-table-copy-name
                     nixos-browse-export-markdown
                     nixos-browse-export-nix))
    (should (equal (command-modes command)
                   '(nixos-browse-options-mode nixos-browse-packages-mode))))
  (should (equal (command-modes 'nixos-thing-at-point-setup) '(nix-mode)))
  (dolist (command '(nixos-flake nixos-option nixos-package
                     nixos-package-local nixos-package-url
                     nixos-refresh-cache))
    (should-not (command-modes command))))

(provide 'nixos-test)
;;; nixos-test.el ends here
