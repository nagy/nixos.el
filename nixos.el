;;; nixos.el --- Browse NixOS options and packages  -*- lexical-binding: t; -*-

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

;; Author: Daniel Nagy <danielnagy@posteo.de>
;; Maintainer: Daniel Nagy <danielnagy@posteo.de>
;; Version: 0.1.0
;; Keywords: tools, unix
;; URL: https://github.com/nagy/nixos.el
;; Package-Requires: ((emacs "31.1") (list-mode "0.1.0") (magit-section "3.0.0") (nix-mode "0"))
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; This package provides interactive `completing-read' interfaces for
;; browsing NixOS options and Nix packages.
;;
;; Data sources are configurable via `defcustom':
;;
;;   - `nixos-options-json-file'  -- NixOS option descriptions
;;     (from the NixOS manual; flake.nix derives it from an empty
;;     NixOS evaluation and bakes the store path in).
;;
;;   - `nixos-search-json-file'   -- output of `nix search --json'
;;     (flake.nix builds it from the same nixpkgs as the evaluation).
;;
;; Commands:
;;
;;   M-x nixos-option   -- browse NixOS options
;;   M-x nixos-package  -- browse Nix packages
;;   M-x nixos-browse-options / nixos-browse-packages -- table views
;;   M-x nixos-package-local / nixos-package-url -- local/remote pkgs
;;
;; Both commands use the standard completion framework, so they work
;; with icomplete, vertico, fido-mode, etc.  Annotation support is
;; provided out of the box.  Each display command and its browse table
;; command share one `list-collection' from `list-mode-collection'.
;;
;; Deep integration:
;;
;;   - `nixos-browse-mode' (major mode) powers the detail buffer with
;;     a `list-detail' map, bookmark support and a `b' key to open
;;     search.nixos.org.
;;
;;   - Browse tables: `nixos-browse-options' / `nixos-browse-packages'
;;     display sortable `list-mode' tables with refresh (`g'),
;;     bookmark support, and Embark export targets.
;;
;;   - `thingatpt' integration: in `nix-mode' buffers, point on a
;;     dotted identifier like `services.foo.enable' yields it via
;;     (thing-at-point 'nixos-option).  Call (nixos-thing-at-point-setup)
;;     from `nix-mode-hook' to enable.
;;
;;   - Completion metadata includes `category' for Embark actions.
;;
;; Usage:
;;
;;   (with-eval-after-load 'nix-mode
;;     (add-hook 'nix-mode-hook #'nixos-thing-at-point-setup))
;; Org link types (nixos-package:, nixos-option:, ...) are provided
;; by the separate opt-in module ol-nixos.el:
;;
;;   (with-eval-after-load 'org
;;     (require 'ol-nixos))

;;; Code:

(require 'json)
(require 'goto-addr)
(require 'list-mode)
(require 'list-mode-collection)
(require 'list-mode-detail)
(require 'magit-section)
(require 'nix-mode)
(require 'thingatpt)
(require 'cl-lib)
(require 'subr-x)
(require 'url-parse)

(declare-function display-buffer-other-window "window")
(declare-function magit-show-commit "magit-diff"
                  (rev &optional args files module))

(defgroup nixos nil
  "Browse NixOS options and packages."
  :group 'tools
  :prefix "nixos-"
  :link '(url-link :tag "Repository" "https://github.com/nagy/nixos.el"))

(defcustom nixos-options-json-file "/etc/nixos-options.json"
  "Path to the NixOS options JSON file.
This file should contain a flat JSON object where each key is a
dotted option path (e.g. \"services.postgresql.enable\") and each
value is an object with at least a \"description\" field.

NixOS can populate this via `environment.etc'.  A package build
substitutes the path with a Nix store path, as the `postPatch' of
flake.nix does."
  :type 'file
  :group 'nixos)

(defcustom nixos-search-json-file "/etc/nixos-search.json"
  "Path to the Nix package search JSON file.
This file should contain the output of `nix search --json'.
Keys typically look like \"legacyPackages.x86_64-linux.htop\".

See the `postPatch' of flake.nix, which builds such a file from
this flake's nixpkgs and substitutes the store path into this
default."
  :type 'file
  :group 'nixos)

(defcustom nixos-annotation-width 70
  "Maximum width of the description annotation shown during completion."
  :type 'integer
  :group 'nixos)

(defcustom nixos-option-search-url-template
  "https://search.nixos.org/options?channel=unstable&query=%s"
  "URL template for browsing an option on search.nixos.org.
%s is replaced with the option name."
  :type 'string
  :group 'nixos)

(defcustom nixos-package-search-url-template
  "https://search.nixos.org/packages?channel=unstable&query=%s"
  "URL template for browsing a package on search.nixos.org.
%s is replaced with the package name."
  :type 'string
  :group 'nixos)

(defcustom nixos-option-groups t
  "Non-nil if the options table groups rows by top-level attribute.
A non-nil value splits the table into one block per first dotted
segment, as in \"services\" or \"programs\", and sorts inside each
block.  A name without a dot lands in its own block.  Set it to nil
for one flat table, then press \\[revert-buffer] in the table buffer."
  :type 'boolean
  :group 'nixos)

(defcustom nixos-display-buffer-action nil
  "Display action for nixos detail buffers.
nil keeps the `pop-to-buffer' default, which selects the new
window.  Set it to `display-buffer-other-window' to open details in
another window.  The table mouse and context menu commands bind
this option for one call."
  :type '(choice (const :tag "Selected window" nil) function)
  :group 'nixos)

;;; Faces

(defface nixos-package-name
  '((t :inherit (package-name bold)))
  "Face for option and package names in nixos detail buffers.
Inherits from `package-name' when available, otherwise `bold'."
  :group 'nixos)

(defface nixos-field-label
  '((t :inherit (package-help-section-name bold)))
  "Face for option group headings in browse tables.
Inherits from `package-help-section-name' when available."
  :group 'nixos)

(defface nixos-description
  '((t :inherit (package-description default)))
  "Face for descriptions in nixos detail buffers.
Inherits from `package-description' when available."
  :group 'nixos)

(defface nixos-version
  '((t :inherit (magit-tag)))
  "Face for package versions in nixos detail and table buffers."
  :group 'nixos)

(defface nixos-license
  '((t :inherit (shadow)))
  "Face for licenses in nixos detail buffers."
  :group 'nixos)

(defface nixos-date
  '((t :inherit (org-date shadow)))
  "Face for the date part of timestamps in nixos detail buffers.
Inherits from `org-date', so a date looks the same as in an Org
buffer, and from `shadow' when Org does not define its face.  Org
stays optional, because Emacs ignores an undefined parent face.

Customize this if you want dates to stand out differently from
regular text; the default is a muted `shadow' style."
  :group 'nixos)

(defface nixos-revision
  '((t :inherit (magit-hash)))
  "Face for the revision/hash value in nixos detail buffers.
Inherits from `magit-hash', so the `Revision:' flake field reads like
the commit object name of a Magit log line."
  :group 'nixos)


;;; Data model

(defun nixos--json-field (table key)
  "Return the value that TABLE holds for KEY, or nil for JSON null."
  (declare (pure t) (side-effect-free t))
  (and (hash-table-p table)
       (let ((value (gethash key table)))
         (and (not (eq value :null)) value))))

(defun nixos--json-list (value)
  "Return JSON VALUE as a list, or nil when it is no list."
  (declare (pure t) (side-effect-free t))
  (cond ((vectorp value) (append value nil))
        ((consp value) value)
        (t nil)))

(cl-defstruct (nixos-option (:constructor nixos-option-create))
  "A NixOS option.
NAME is the dotted option path.  TYPE, DEFAULT, EXAMPLE and
DECLARATIONS hold the values from the option JSON, with JSON null
as nil.  DESCRIPTION is the option description, or nil."
  name type default description example declarations)

(defun nixos-option-from-json (name data)
  "Return a `nixos-option' for NAME from parsed JSON hash DATA."
  (nixos-option-create
   :name name
   :type (nixos--json-field data "type")
   :default (nixos--json-field data "default")
   :description (nixos--json-field data "description")
   :example (nixos--json-field data "example")
   :declarations (nixos--json-list
                  (nixos--json-field data "declarations"))))

(cl-defstruct (nixos-input (:constructor nixos-input-create))
  "A build input of a Nix package.
NAME is the input package name, or nil.  STORE-PATH is the store
path of the input, or nil when it has none."
  name store-path)

(defun nixos--parse-inputs (deps)
  "Return a list of `nixos-input' for dependency vector DEPS."
  (when (and (vectorp deps) (> (length deps) 0))
    (mapcar (lambda (dep)
              (nixos-input-create
               :name (and (hash-table-p dep) (gethash "name" dep))
               :store-path (and (hash-table-p dep)
                                (gethash "storePath" dep))))
            (append deps nil))))

(defun nixos--parse-maintainers (meta)
  "Return the maintainer names held in metadata META, or nil."
  (let ((maintainers (nixos--json-field meta "maintainers")))
    (when maintainers
      (delq nil
            (mapcar (lambda (entry)
                      (when (hash-table-p entry)
                        (or (gethash "name" entry) "")))
                    (nixos--json-list maintainers))))))

(cl-defstruct (nixos-package (:constructor nixos-package-create))
  "A Nix package from any source.
NAME is the display name and PNAME the source package name.  VERSION,
DESCRIPTION, HOMEPAGE, REPOSITORY and LICENSE hold package metadata.
MAINTAINERS is a list of maintainer names.  OUT-PATH is the store
path, and POSITION the source position string.  INPUTS and
NATIVE-INPUTS are lists of `nixos-input'.  SOURCE is nil,
(local . DIR) or (url . URL).  META is the raw metadata hash table."
  name pname version description homepage repository license
  maintainers out-path position inputs native-inputs source meta)

(defun nixos--make-package (name info meta pname source)
  "Return a `nixos-package' for NAME.
INFO is a package info alist, META its metadata hash table, PNAME
the source package name and SOURCE the package origin."
  (let ((version (and (hash-table-p meta)
                      (or (gethash "version" meta)
                          (alist-get 'version info)
                          ""))))
    (nixos-package-create
     :name name
     :pname pname
     :version version
     :description (nixos--json-field meta "description")
     :homepage (nixos--json-field meta "homepage")
     :repository (alist-get 'repository info)
     :license (and (hash-table-p meta) (gethash "license" meta))
     :maintainers (nixos--parse-maintainers meta)
     :out-path (alist-get 'outPath info)
     :position (alist-get 'position info)
     :inputs (nixos--parse-inputs (alist-get 'buildInputs info))
     :native-inputs (nixos--parse-inputs
                     (alist-get 'nativeBuildInputs info))
     :source source
     :meta meta)))

(defun nixos-package-from-info (name info &optional source)
  "Return a `nixos-package' for NAME from package info alist INFO.
SOURCE is the package origin as understood by
`nixos--browse-source'."
  (let ((meta (alist-get 'meta info)))
    (nixos--make-package name info meta (alist-get 'pname info) source)))

(defun nixos-package-from-search (name data)
  "Return a `nixos-package' for NAME from search JSON hash DATA."
  (nixos--make-package name nil data (nixos--json-field data "pname") nil))

(defun nixos--package-summary (package)
  "Return the summary line of PACKAGE, or nil when PACKAGE is nil."
  (and package
       (or (nixos-package-description package)
           (nixos-package-pname package)
           "")))

(cl-defstruct (nixos-flake-type (:constructor nixos-flake-type-create))
  "A flake output type that Nix itself names.
NAME is the type string from `nix flake show', such as
\"derivation\"."
  name)

(defun nixos--flake-type-from-json (type)
  "Return TYPE as a `nixos-flake-type', or nil when TYPE is not a string."
  (when (stringp type)
    (nixos-flake-type-create :name type)))

(cl-defmethod list-value-text ((value nixos-flake-type))
  "Return the Nix-chosen name of VALUE in the builtin face."
  (propertize (nixos-flake-type-name value)
              'list-value value
              'face 'font-lock-builtin-face))

(cl-defstruct (nixos-flake-node (:constructor nixos-flake-node-create))
  "One leaf output of a Nix flake.
PATH is the full dotted output path.  TYPE is the `nixos-flake-type'
that Nix names, or nil.  NAME is the derivation or configuration name,
or nil.  DESCRIPTION is the node description, or nil.  REF is the flake
reference that the node came from, or nil."
  path type name description ref)

(defun nixos--flake-node-from-json (path data &optional ref)
  "Return a `nixos-flake-node' for PATH from leaf hash DATA.
REF is the flake reference the leaf came from."
  (nixos-flake-node-create
   :path path
   :type (nixos--flake-type-from-json (nixos--json-field data "type"))
   :name (nixos--json-field data "name")
   :description (nixos--json-field data "description")
   :ref ref))

(cl-defstruct (nixos-flake-overview (:constructor nixos-flake-overview-create))
  "A whole-flake overview.
REF is the flake reference.  CACHE maps output paths to
`nixos-flake-node' objects.  META is the raw flake metadata hash
table, or nil.  INPUTS is the lock input tree, or nil."
  ref cache meta inputs)

(cl-defstruct (nixos-commit (:constructor nixos-commit-create))
  "A commit that a flake revision names.
REVISION is the commit object name.  DIRECTORY is a local Git
working tree that can resolve it, or nil.  URL is the forge commit
page, or nil."
  revision directory url)

(defun nixos--magit-available-p ()
  "Return non-nil when Magit can show a commit."
  (or (featurep 'magit)
      (and (require 'magit nil t) t)))

(defun nixos--commit-target-p (commit)
  "Return non-nil when COMMIT has a directory or URL to visit."
  (let ((directory (nixos-commit-directory commit)))
    (or (and directory (file-directory-p directory))
        (nixos-commit-url commit))))

(cl-defmethod list-value-text ((value nixos-commit))
  "Return VALUE as the revision text of COMMIT.
The text keeps the value under `list-value' and paints in
`nixos-revision'.  A commit with a directory or URL answers a
click as well."
  (let* ((revision (nixos-commit-revision value))
         (target (nixos--commit-target-p value))
         (text (propertize revision
                           'list-value value
                           'face 'nixos-revision
                           'help-echo (if target
                                          (format "Visit commit %s" revision)
                                        (format "Commit %s" revision)))))
    (when target
      (put-text-property 0 (length text) 'mouse-face 'highlight text)
      (put-text-property 0 (length text) 'follow-link t text))
    text))

(cl-defmethod list-value-section ((value nixos-commit))
  "Return VALUE as a `commit' section when Magit can show it.
A commit without a local directory keeps a plain leaf section;
its typed value still visits a forge commit URL or signals when
it has no target."
  (let ((revision (nixos-commit-revision value))
        (directory (nixos-commit-directory value)))
    (when (and revision
               directory
               (file-directory-p directory)
               (nixos--magit-available-p))
      (cons 'commit revision))))

(cl-defmethod list-value-visit ((value nixos-commit))
  "Visit VALUE as a commit.
Show it with `magit-show-commit' in its local repository when
Magit is available, otherwise browse its forge commit URL."
  (let* ((revision (nixos-commit-revision value))
         (directory (nixos-commit-directory value))
         (url (nixos-commit-url value)))
    (cond
     ((and directory
           (file-directory-p directory)
           (nixos--magit-available-p))
      (let ((default-directory (file-name-as-directory directory)))
        (magit-show-commit revision)))
     (url (browse-url url))
     ((and directory (file-directory-p directory))
      (user-error "Magit is required to show commit %s" revision))
     (t (user-error "No directory or URL for commit %s" revision)))))


;;; Cache

(defvar nixos--options-cache nil
  "Cached hash table of `nixos-option' objects keyed by name.")

(defvar nixos--packages-cache nil
  "Cached hash table of `nixos-package' objects keyed by name.")

(defvar nixos--packages-keys nil
  "Cached list of short package names (prefix stripped).")

(defvar nixos--package-key-prefix nil
  "The system attribute prefix of the loaded nix search JSON.
E.g. \"legacyPackages.x86_64-linux.\".  Derived from the first key of
`nixos-search-json-file' in `nixos--packages-load', so the package is
correct on every Nix platform.  Nil until the package data is loaded.")

(defvar nixos--package-meta-cache nil
  "Hash table memoizing `nixos--package-meta' results.
Keys are package names, values are `nixos-package' objects.
Memoized because nix store paths are immutable — the metadata
for a given package name never changes.")

(defvar nixos--nixpkgs-root nil
  "Cached nixpkgs source root, discovered from NIX_PATH on first use.
Set by `nixos--ensure-nixpkgs-root' via nix-instantiate.
Since store paths are immutable, this cache never expires.")

(defvar nixos--flake-cache nil
  "Cached hash table of `nixos-flake-node' objects from `nixos-flake'.
Keys are full dotted output paths (e.g.
\"packages.x86_64-linux.hello\").")

(defvar nixos--flake-ref nil
  "The flake reference currently loaded into `nixos--flake-cache'.")

(defun nixos--options-load ()
  "Load NixOS options from `nixos-options-json-file' into cache.
Returns the cached hash table of `nixos-option' objects."
  (unless nixos--options-cache
    (setq nixos--options-cache
          (if (file-readable-p nixos-options-json-file)
              (with-temp-buffer
                (insert-file-contents nixos-options-json-file)
                (goto-char (point-min))
                (let ((raw (json-parse-buffer))
                      (table (make-hash-table :test 'equal)))
                  (when (hash-table-p raw)
                    (maphash (lambda (name data)
                               (puthash name
                                        (nixos-option-from-json name data)
                                        table))
                             raw))
                  table))
            (make-hash-table :test 'equal))))
  nixos--options-cache)

(defconst nixos--package-output-re
  "\\`\\(?:legacyPackages\\|packages\\)\\.\\([a-z0-9_-]+\\)\\."
  "Regexp matching the output prefix of a `nix search' key.
`nix search' emits keys like \"legacyPackages.x86_64-linux.htop\"
and, for a flake whose packages live in `packages', like
\"packages.x86_64-linux.htop\".")

(defun nixos--packages-load ()
  "Load Nix packages from `nixos-search-json-file' into cache.
Returns the cached hash table of `nixos-package' objects."
  (unless nixos--packages-cache
    (if (file-readable-p nixos-search-json-file)
        (let ((raw (with-temp-buffer
                     (insert-file-contents nixos-search-json-file)
                     (goto-char (point-min))
                     (json-parse-buffer))))
          (let* ((keys (and (hash-table-p raw) (hash-table-keys raw)))
                 ;; Derive the prefix from the first key that carries
                 ;; an output prefix, and strip each key by its own
                 ;; match, so a JSON that mixes `legacyPackages' and
                 ;; `packages' leaks neither.
                 (prefix (or (car (sort (delete-dups
                                         (delq nil
                                               (mapcar
                                                (lambda (key)
                                                  (when (string-match
                                                         nixos--package-output-re
                                                         key)
                                                    (substring key 0 (match-end 0))))
                                                keys)))
                                    #'string<))
                            ""))
                 (packages (make-hash-table :test 'equal)))
            (dolist (key keys)
              (let ((name (if (string-match nixos--package-output-re key)
                              (substring key (match-end 0))
                            key)))
                (puthash name
                         (nixos-package-from-search
                          name (gethash key raw))
                         packages)))
            (setq nixos--package-key-prefix prefix
                  nixos--packages-cache packages
                  nixos--packages-keys
                  (sort (hash-table-keys packages) #'string<))))
      (setq nixos--packages-cache (make-hash-table :test 'equal)
            nixos--packages-keys nil
            nixos--package-key-prefix "")))
  nixos--packages-cache)

(defun nixos-refresh-cache ()
  "Discard cached option and package data.
The next `nixos-option' or `nixos-package' invocation will reload
from the JSON files.

Clears the options, packages and package-metadata caches.
`nixos--nixpkgs-root' is intentionally NOT cleared: the nixpkgs
store path never changes within a session, so re-discovering it
would be wasted work (see `nixos--ensure-nixpkgs-root')."
  (interactive)
  (setq nixos--options-cache nil
        nixos--packages-cache nil
        nixos--packages-keys nil
        nixos--package-key-prefix nil
        nixos--package-meta-cache nil
        nixos--flake-cache nil
        nixos--flake-ref nil)
  (message "nixos: cache cleared"))

(defun nixos--ensure-nixpkgs-root ()
  "Ensure `nixos--nixpkgs-root' is set from NIX_PATH.
Calls nix-instantiate once to query `builtins.nixPath',
then extracts the first `<nixpkgs>' entry.  Result is cached
permanently since Nix store paths are immutable.

Unlike `nixos-refresh-cache', this cache is deliberately never
cleared: nixpkgs store paths never change within a session, so a
cleared cache would only mean re-running nix-instantiate for the
same value.  When the nixpkgs channel changes (e.g. a NixOS
upgrade), the Emacs session is restarted anyway."
  (unless nixos--nixpkgs-root
    (condition-case err
        (with-temp-buffer
          (when (zerop (call-process nix-instantiate-executable nil t nil
                                     "--json" "--eval" "--expr"
                                     "builtins.nixPath"))
            (goto-char (point-min))
            (let ((entries (json-parse-buffer)))
              (when (vectorp entries)
                (catch 'found
                  (dotimes (i (length entries))
                    (let ((entry (aref entries i)))
                      (when (and (hash-table-p entry)
                                 (equal (gethash "prefix" entry) "nixpkgs"))
                        (setq nixos--nixpkgs-root (gethash "path" entry))
                        (throw 'found t)))))))))
      (file-missing (ignore err))))
  nixos--nixpkgs-root)

(defun nixos-nixpkgs-path ()
  "Return the store path of the first `<nixpkgs>' NIX_PATH entry.
Return nil when NIX_PATH has none or nix-instantiate is unavailable."
  (nixos--ensure-nixpkgs-root))


;;; Helpers

(defun nixos--trim-description (desc)
  "Collapse newlines in DESC and truncate to `nixos-annotation-width' columns."
  (when (and desc (not (string-empty-p desc)))
    (truncate-string-to-width (string-replace "\n" " " desc)
                              nixos-annotation-width)))

(defun nixos--annotate (description)
  "Return a right-aligned annotation string for DESCRIPTION."
  (when-let* ((trimmed (nixos--trim-description description)))
    (concat (propertize " " 'display '(space :align-to center))
            trimmed)))

(defun nixos--search-names (type term)
  "Return names of TYPE matching TERM as a substring.
TYPE is `option' or `package'.  Matches against the loaded
cache; package names are the short attribute names (system
prefix stripped).  Shared by table bookmarks and the Org
`nixos-*-search:' link types."
  (let ((re (regexp-quote term)))
    (cl-case type
      (option
       (cl-remove-if-not (lambda (name) (string-match-p re name))
                         (hash-table-keys (nixos--options-load))))
      (package
       (nixos--packages-load)
       (cl-remove-if-not (lambda (name) (string-match-p re name))
                         nixos--packages-keys))
      (t (user-error "Unknown type %s" type)))))

(defun nixos--search-names-or-error (type term)
  "Return the names of TYPE that TERM matches, or signal a `user-error'.
A nil name list means no filter at all, so an empty result would
open the whole table under a buffer name that claims a search."
  (or (nixos--search-names type term)
      (user-error "No %s matches `%s'"
                  (if (eq type 'option) "NixOS option" "Nix package")
                  term)))


;;; Options

(defun nixos--option-annotate (candidate)
  "Return the completion annotation for NixOS option CANDIDATE."
  (let ((option (gethash candidate (nixos--options-load))))
    (nixos--annotate (and option (nixos-option-description option)))))


;;; Packages

(defun nixos--package-from-cache (name)
  "Return the cached `nixos-package' named NAME, or nil."
  (gethash name (nixos--packages-load)))

(defun nixos--package-annotate (candidate)
  "Return the completion annotation for Nix package CANDIDATE."
  (nixos--annotate
   (nixos--package-summary (nixos--package-from-cache candidate))))


;;; Browse Major Mode

(defvar-keymap nixos-browse-mode-map
  :doc "Keymap for `nixos-browse-mode'.
The detail keys, fold keys and typed value keys come from
`list-detail-mode-map'."
  :parent list-detail-mode-map
  "b" #'nixos-browse-search-url
  "r" #'nixos-browse-show-requisites
  "w" #'nixos-browse-copy-store-path)

(define-derived-mode nixos-browse-mode list-detail-mode "NixOS-Browse"
  "Major mode for browsing NixOS option / package details.

\\{nixos-browse-mode-map}
The buffer prints the detail map of its row through
`list-detail-mode'.  \\[magit-section-toggle] folds the section at
point, `n' and `p' move between lines, `RET' opens the typed value
at point, `b' opens the search URL and `r' shows the requisites."
  :interactive nil
  (setq-local bookmark-make-record-function #'nixos--bookmark-make-record)
  (setq-local revert-buffer-function #'nixos-browse-refresh)
  (setq-local imenu-create-index-function #'nixos--browse-imenu-index)
  ;; A renderer points `default-directory' at a store path or at the
  ;; nixpkgs root, so the directory of the buffer is not the directory
  ;; that the mode body sees.
  (setq-local list-buffers-directory nil)
  ;; A description, an example and a flake description can hold a URL.
  ;; `goto-address-mode' marks it with an overlay, so the text of the
  ;; buffer stays plain and the URL opens with its own keys.
  (goto-address-mode 1))

(defvar-local nixos--browse-type nil
  "The type of item in the current browse buffer: `option' or `package'.")

(defvar-local nixos--browse-name nil
  "The name of the option or package in the current browse buffer.")

(defvar-local nixos--browse-out-path nil
  "Store path of the package in the current browse buffer, if any.")

(defvar-local nixos--browse-source nil
  "Where the package in the current browse buffer came from.
nil for a nixpkgs package (or an option); (local . DIR) for a
package evaluated from DIR/default.nix; (url . URL) for a
package evaluated from a tarball at URL.  Used by
`nixos-browse-refresh' and bookmarks to re-evaluate the same
source.

A non-nil source also means that the renderer does not point
`default-directory' at the store path: the buffer shows a local
project or a remote tarball, not an installed package.  Extend
this enum for a new origin.  Do not add a parallel boolean flag.")

(defvar-local nixos--browse-flake-ref nil
  "The flake reference for the node in the current browse buffer.
Used by `nixos-browse-refresh' and bookmarks to re-run
`nix flake show' for the same flake.")

(defvar-local nixos--flake-input-indent 2
  "Spaces that one level adds in a flake input tree.
The flake overview keeps `list-detail-indent' at zero and indents
its input tree through this value instead.")

(defvar-local nixos--browse-position nil
  "Source position (`meta.position') of the package in the current buffer.
The value is a string of the form \"/nix/store/.../package.nix:LINE\",
or nil when the package has no such field.")

(defun nixos--browse-setup (type name &optional out-path source position)
  "Configure the current buffer for browsing TYPE (option or package) NAME.
OUT-PATH is the package store path, if any.  SOURCE is the
package origin as understood by `nixos--browse-source'.
POSITION is the package's `meta.position' string, if any."
  (setq nixos--browse-type type
        nixos--browse-name name
        nixos--browse-out-path out-path
        nixos--browse-source source
        nixos--browse-position position))


;;; Detail rows and maps

(cl-defgeneric nixos-detail-map (object)
  "Return the detail map of OBJECT.")

(cl-defmethod nixos-detail-map ((object t))
  "Signal that OBJECT has no detail map."
  (user-error "No detail map for %S" (type-of object)))

(cl-defstruct (nixos-detail-row (:include list-row)
                                (:constructor nixos-detail-row-create))
  "Row that supplies the detail map of one nixos detail buffer.
OBJECT is the `nixos-option', `nixos-package', `nixos-flake-node' or
`nixos-flake-overview' that the buffer shows."
  object)

(cl-defmethod list-row-details ((row nixos-detail-row))
  "Return the detail map of ROW."
  (nixos-detail-map (nixos-detail-row-object row)))

(defun nixos--propertize (string face)
  "Return STRING painted with FACE under both face properties.
`face' names FACE for a caller that reads a text property, and
`font-lock-face' keeps the paint.  `magit-section-mode' sets
`font-lock-defaults', so `font-lock-mode' turns on in a detail
buffer, and fontification removes a plain `face' property."
  (declare (pure t) (side-effect-free t))
  (propertize string 'face face 'font-lock-face face))

(defun nixos--link-key (text action help)
  "Return TEXT as a detail map key that visits ACTION.
HELP is the help text of the key."
  (list-value-text (list-link-create :text text :action action :help help)))

(defconst nixos--flake-forge-hosts
  '(("github" . "https://github.com")
    ("gitlab" . "https://gitlab.com")
    ("sourcehut" . "https://git.sr.ht"))
  "Forge prefixes of a flake reference, as (NAME . HOST) conses.")

(defun nixos--forge-ref-parts (ref)
  "Return (FORGE HOST OWNER REPO REV) for forge reference REF, or nil.
REF names a forge reference with an optional pinned REV as a third
path segment.  A REF with another prefix, a query, or a wrong shape
returns nil."
  (when (and (stringp ref) (not (string-search "?" ref)))
    (let* ((colon (string-search ":" ref))
           (forge (and colon (substring ref 0 colon)))
           (host (cdr (assoc forge nixos--flake-forge-hosts)))
           (parts (and colon (split-string (substring ref (1+ colon)) "/"))))
      (when (and host
                 (memq (length parts) '(2 3))
                 (not (cl-some #'string-empty-p parts)))
        (list forge host (nth 0 parts) (nth 1 parts) (nth 2 parts))))))

(defun nixos--forge-ref-url (ref)
  "Return the web URL of flake reference REF, or nil.
REF names an input, as `github:OWNER/REPO', with an optional pinned
REV as a third path segment.  GitHub, GitLab and sourcehut expand,
and a pin points at the commit page of its forge.  A REF with another
prefix, a query, or a wrong shape returns nil, so the caller keeps the
literal reference."
  (when-let* ((parts (nixos--forge-ref-parts ref)))
    (let* ((forge (nth 0 parts))
           (host (nth 1 parts))
           (owner (nth 2 parts))
           (repo (nth 3 parts))
           (rev (nth 4 parts))
           (tree (if (equal forge "gitlab") "-/tree/" "tree/")))
      (if rev
          (format "%s/%s/%s/%s%s" host owner repo tree rev)
        (format "%s/%s/%s" host owner repo)))))

(defun nixos--forge-commit-url (ref)
  "Return the commit page URL of forge reference REF, or nil.
REF names a forge reference with a pinned revision, as
`github:OWNER/REPO/REV'."
  (when-let* ((parts (nixos--forge-ref-parts ref))
              (rev (nth 4 parts)))
    (let ((forge (nth 0 parts))
          (host (nth 1 parts))
          (owner (nth 2 parts))
          (repo (nth 3 parts)))
      (format "%s/%s/%s/%s%s"
              host owner repo
              (if (equal forge "gitlab") "-/commit/" "commit/")
              rev))))

(defun nixos--url-value (url)
  "Return URL as a typed URL value, or as plain text when it names no URL.
A URL is any string whose expanded form has a URI scheme, either
followed by `://` or a slash, or a Nix forge reference, including
one with a query that `nixos--forge-ref-url' leaves unexpanded."
  (let ((expanded (and (stringp url)
                       (or (nixos--forge-ref-url url) url))))
    (if (and expanded
             (or (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*:\\(?://\\|/\\)"
                                 expanded)
                 (string-match-p "\\`\\(github\\|gitlab\\|sourcehut\\):"
                                 expanded)))
        (url-generic-parse-url expanded)
      url)))

(defun nixos--reference-value (ref)
  "Return REF as a typed URL or path value, or as plain text."
  (if (not (stringp ref))
      ref
    (let ((url (nixos--url-value ref)))
      (cond
       ((eq (type-of url) 'url) url)
       ((string-match-p "\\`[/~]" ref)
        (list-path-create :path ref))
       (t ref)))))

(defun nixos--position-parts (position)
  "Return (FILE LINE COLUMN) for POSITION, or nil."
  (when (and (stringp position)
             (string-match
              "\\`\\(.+?\\):\\([0-9]+\\)\\(?::\\([0-9]+\\)\\)?\\'"
              position))
    (list (match-string 1 position)
          (string-to-number (match-string 2 position))
          (and (match-string 3 position)
               (string-to-number (match-string 3 position))))))

(defun nixos--position-file (position)
  "Return the file that POSITION names, or POSITION itself.
POSITION is a `FILE:LINE[:COLUMN]' string from `meta.position'."
  (if-let* ((parts (nixos--position-parts position)))
      (car parts)
    position))

(defun nixos--position-value (position)
  "Return POSITION as a `list-path' value, or nil."
  (when (and (stringp position) (not (string-empty-p position)))
    (if-let* ((parts (nixos--position-parts position)))
        (list-path-create :path (nth 0 parts)
                          :line (nth 1 parts)
                          :column (nth 2 parts))
      (list-path-create :path position))))

(defun nixos--option-details (option)
  "Return the detail map of OPTION."
  (append
   (list (cons "Name" (list-cell (nixos-option-name option)
                                 'nixos-package-name))
         (cons "Type" (or (nixos-option-type option) ""))
         (cons "Default"
               (nixos--value-to-string (nixos-option-default option))))
   (when-let* ((desc (nixos-option-description option)))
     (list (cons "Description" (list-cell desc 'nixos-description))))
   (list (cons "Example"
               (nixos--value-to-string (nixos-option-example option))))
   (when-let* ((decls (nixos-option-declarations option)))
     (let ((items (mapcar (lambda (decl) (cons decl nil)) decls)))
       (when items
         (list (cons "Declared by" items)))))))

(cl-defmethod nixos-detail-map ((option nixos-option))
  "Return the detail map of OPTION."
  (nixos--option-details option))

(defun nixos--license-string (license)
  "Return the display string of LICENSE from the metadata of a package."
  (cond ((hash-table-p license) (gethash "fullName" license))
        ((vectorp license)
         (mapconcat (lambda (l) (or (gethash "fullName" l) "")) license ", "))
        ((stringp license) license)
        (t (nixos--value-to-string license))))

(defun nixos--build-input-details (inputs)
  "Return the detail section map of build INPUTS.
INPUTS is a list of `nixos-input'.  Duplicate input names get a
numbered suffix, because a detail map resolves a key to one value
and the key must stay unique."
  (when inputs
    (let ((counts (make-hash-table :test #'equal))
          (used (make-hash-table :test #'equal)))
      (mapcar
       (lambda (input)
         (let* ((name (nixos-input-name input))
                (store (nixos-input-store-path input))
                (base (or name "???"))
                (count (1+ (gethash base counts 0)))
                (label (if (= count 1) base (format "%s (%d)" base count))))
           (while (gethash label used)
             (setq count (1+ count)
                   label (format "%s (%d)" base count)))
           (puthash base count counts)
           (puthash label t used)
           (if name
               (cons (nixos--link-key
                      label
                      (lambda () (nixos-package name))
                      (format "Browse package: %s" name))
                     (and store (list-path-create :path store)))
             (cons label nil))))
       inputs))))

(defun nixos--package-details (package)
  "Return the detail map of PACKAGE."
  (let* ((meta (nixos-package-meta package))
         (out-path (nixos-package-out-path package))
         (version (nixos-package-version package))
         (repo (nixos-package-repository package))
         (details (list (cons "Name"
                              (list-cell (nixos-package-name package)
                                         'nixos-package-name)))))
    (cl-flet ((add (label value)
                (push (cons label value) details)))
      (when out-path
        (add "Store path" (list-path-create :path out-path)))
      (when meta
        (when-let* ((desc (nixos-package-description package)))
          (add "Description" (list-cell desc 'nixos-description)))
        (add "Version"
             (list-cell (or version "") 'nixos-version))
        (when-let* ((homepage (nixos-package-homepage package)))
          (add "Homepage" (nixos--url-value homepage)))
        (when (and repo (stringp repo) (not (string-empty-p repo)))
          (add "Repository" (nixos--url-value repo)))
        (when-let* ((pos (nixos--position-value
                          (nixos-package-position package))))
          (add "Position" pos))
        (when-let* ((license (nixos-package-license package)))
          (add "License"
               (list-cell (or (nixos--license-string license) "")
                          'nixos-license))))
      (when-let* ((maintainers (nixos-package-maintainers package)))
        (add "Maintainers"
             (mapcar (lambda (name) (cons name nil)) maintainers)))
      (when-let* ((inputs (nixos--build-input-details
                           (nixos-package-inputs package))))
        (add "Build Inputs" inputs))
      (when-let* ((inputs (nixos--build-input-details
                           (nixos-package-native-inputs package))))
        (add "Native Build Inputs" inputs)))
    (nreverse details)))

(cl-defmethod nixos-detail-map ((package nixos-package))
  "Return the detail map of PACKAGE."
  (nixos--package-details package))

(defun nixos--flake-details (node)
  "Return the detail map of flake NODE."
  (append
   (when-let* ((type (nixos-flake-node-type node)))
     (list (cons "Type" type)))
   (list (cons "Path" (nixos-flake-node-path node)))
   (when-let* ((node-name (nixos-flake-node-name node)))
     (list (cons "Name" node-name)))
   (when-let* ((desc (nixos-flake-node-description node))
               ((not (string-empty-p desc))))
     (list (cons "Description" (list-cell desc 'nixos-description))))
   (when-let* ((ref (nixos-flake-node-ref node)))
     (list (cons "Flake" (nixos--reference-value ref))))))

(cl-defmethod nixos-detail-map ((node nixos-flake-node))
  "Return the detail map of flake NODE."
  (nixos--flake-details node))

(defun nixos--file-url-path (url)
  "Return the local path named by file URL URL, or nil."
  (when (stringp url)
    (let ((prefix (cond ((string-prefix-p "git+file://" url) "git+file://")
                        ((string-prefix-p "file://" url) "file://"))))
      (when prefix
        (let* ((path (substring url (length prefix)))
               (query (string-search "?" path)))
          (url-unhex-string (if query (substring path 0 query) path)))))))

(defun nixos--flake-commit-directory (meta)
  "Return the local Git directory of flake metadata META, or nil."
  (let* ((locked (nixos--json-field meta "locked"))
         (locked-url (and (hash-table-p locked)
                          (nixos--json-field locked "url")))
         (url (nixos--json-field meta "url")))
    (or (nixos--file-url-path locked-url)
        (nixos--file-url-path url))))

(defun nixos--flake-commit-url (meta revision)
  "Return the forge commit URL of flake metadata META for REVISION."
  (let* ((locked (nixos--json-field meta "locked"))
         (type (and (hash-table-p locked)
                    (nixos--json-field locked "type")))
         (owner (and (hash-table-p locked)
                     (nixos--json-field locked "owner")))
         (repo (and (hash-table-p locked)
                    (nixos--json-field locked "repo")))
         (url (nixos--json-field meta "url"))
         (ref (cond
               ((and (stringp type) (stringp owner) (stringp repo))
                (format "%s:%s/%s/%s" type owner repo revision))
               ((stringp url)
                (car (split-string url "?"))))))
    (nixos--forge-commit-url ref)))

(defun nixos--flake-commit (meta revision)
  "Return a `nixos-commit' from flake metadata META for REVISION."
  (nixos-commit-create
   :revision revision
   :directory (nixos--flake-commit-directory meta)
   :url (nixos--flake-commit-url meta revision)))

(defun nixos--flake-metadata-details (meta)
  "Return the detail map fields from flake metadata META.
META is the hash table from `nix flake metadata --json', or nil."
  (and (hash-table-p meta)
       (let ((desc (gethash "description" meta))
             (path (gethash "path" meta))
             (url (gethash "url" meta))
             (rev (gethash "revision" meta))
             (last (gethash "lastModified" meta)))
         (delq nil
               (list
                (when (and desc (not (string-empty-p desc)))
                  (cons "Description" (list-cell desc 'nixos-description)))
                (when (and path (not (string-empty-p path)))
                  (cons "Path" (list-path-create :path path
                                                  :kind 'directory)))
                (when (and url (not (string-empty-p url)))
                  (cons "URL" (nixos--url-value url)))
                (when (and rev (not (string-empty-p rev)))
                  (cons "Revision" (nixos--flake-commit meta rev)))
                (when (and last (not (eq last :null)))
                  (cons "Last modified"
                        (list-time-create
                         :time (seconds-to-time last)
                         :face 'nixos-date))))))))

(defun nixos--flake-input-source (node)
  "Return the source of input NODE as typed display text, or nil.
The source is formatted from the node's \"locked\"/\"original\"
attrsets.  For github inputs this is \"github:OWNER/REPO/REV\"; for
local path/file inputs the path abbreviates.  When a lastModified
timestamp is present, the date is appended in parens."
  (when (hash-table-p node)
    (let* ((locked (gethash "locked" node))
           (orig (gethash "original" node))
           (type (or (and (hash-table-p locked) (gethash "type" locked))
                     (and (hash-table-p orig) (gethash "type" orig))))
           (owner (and (hash-table-p locked) (gethash "owner" locked)))
           (repo (and (hash-table-p locked) (gethash "repo" locked)))
           (rev (and (hash-table-p locked) (gethash "rev" locked)))
           (url (or (and (hash-table-p locked) (gethash "url" locked))
                    (and (hash-table-p orig) (gethash "url" orig))))
           (last (and (hash-table-p locked) (gethash "lastModified" locked)))
           (src (cond
                 ((and (equal type "github") owner repo rev)
                  (format "github:%s/%s/%s" owner repo rev))
                 ((stringp url)
                  (if (string-prefix-p "file://" url)
                      (url-unhex-string (substring url 7))
                    url))
                 (t nil))))
      (when src
        (let ((text (list-value-text (nixos--reference-value src))))
          (if (and last (not (eq last :null)))
              (concat text " ("
                      (list-value-text
                       (list-time-create
                        :time (seconds-to-time last)
                        :format "%Y-%m-%d %H:%M:%S"
                        :face 'nixos-date))
                      ")")
            text))))))

(defun nixos--flake-input-tree (nodes root)
  "Return the input tree of NODES rooted at ROOT.
NODES is the \"locks.nodes\" hash table and ROOT the node id of the
flake itself.  Each node is (NAME SOURCE CHILDREN...), where SOURCE
is the source of the input or nil, and each child has the same
shape.  An input that follows another input renders as (NAME follows
PATH), where PATH names every component of the lock entry that the
input follows."
  (cl-labels ((inputs-of (node)
                (and (hash-table-p node) (gethash "inputs" node)))
              (names-of (inputs)
                (and inputs
                     (sort (let (names)
                             (maphash (lambda (name _) (push name names))
                                      inputs)
                             names)
                           #'string<)))
              (walk (node-id visited)
                (let* ((inputs (inputs-of (gethash node-id nodes)))
                       (names (names-of inputs)))
                  (mapcar
                   (lambda (name)
                     (let ((value (gethash name inputs)))
                       (if (vectorp value)
                           (list name 'follows
                                 (mapconcat #'identity value "/"))
                         (let ((child (gethash value nodes)))
                           (append (list name (nixos--flake-input-source child))
                                   (unless (or (null value)
                                               (member value visited))
                                     (walk value (cons value visited))))))))
                   names))))
    (walk root (list root))))

(defun nixos--flake-inputs (meta)
  "Return the input tree of the flake metadata META, or nil."
  (and (hash-table-p meta)
       (let ((locks (gethash "locks" meta)))
         (and (hash-table-p locks)
              (nixos--flake-input-tree (gethash "nodes" locks)
                                       (gethash "root" locks))))))

(defun nixos--make-flake-overview (ref cache &optional meta)
  "Return a `nixos-flake-overview' for REF from CACHE and META."
  (nixos-flake-overview-create
   :ref ref
   :cache cache
   :meta meta
   :inputs (nixos--flake-inputs meta)))

(defun nixos--flake-input-details (nodes &optional depth)
  "Return the detail map tree of flake input NODES at DEPTH.
Each key carries one `nixos--flake-input-indent' per level, because
the flake overview keeps `list-detail-indent' at zero so the
top-level input items stay flush."
  (let ((prefix (make-string (* (or depth 0) nixos--flake-input-indent)
                             ?\s)))
    (mapcar
     (lambda (node)
       (let* ((name (car node))
              (source (cadr node))
              (children (unless (eq source 'follows) (cddr node)))
              (label (cond
                      ((eq source 'follows)
                       (format "%s follows input '%s'" name (nth 2 node)))
                      (source (concat name ": " source))
                      (t name))))
         (cons (concat prefix label)
               (when children
                 (nixos--flake-input-details
                  children (1+ (or depth 0)))))))
     nodes)))

(defun nixos--flake-output-details (cache ref)
  "Return the detail section map of the outputs of CACHE and REF."
  (let* ((names (sort (hash-table-keys cache) #'string<))
         (max-type (apply #'max
                          0
                          (mapcar (lambda (name)
                                    (let ((node (gethash name cache)))
                                      (if-let* ((type (nixos-flake-node-type
                                                       node)))
                                          (string-width
                                           (nixos-flake-type-name type))
                                        0)))
                                  names))))
    (mapcar
     (lambda (name)
       (let* ((node (gethash name cache))
              (type (nixos-flake-node-type node))
              (desc (nixos--trim-description
                     (nixos-flake-node-description node)))
              (action (lambda () (nixos--display-flake node ref)))
              (help (format "View output: %s" name))
              (value (cond
                      ((and type desc)
                       (list-cell
                        (list-value-text type) nil
                        (make-string (+ 1 (- max-type
                                             (string-width
                                              (nixos-flake-type-name type))))
                                     ?\s)
                        'default
                        desc 'nixos-description))
                      (type (list-cell (list-value-text type) nil))
                      (desc (list-cell desc 'nixos-description))
                      (t nil))))
         (cons (nixos--link-key name action help)
               (and value
                    (list-link-create :text value
                                      :action action
                                      :help help)))))
     names)))

(defun nixos--flake-overview-details (overview)
  "Return the detail map of flake OVERVIEW."
  (let ((ref (nixos-flake-overview-ref overview))
        (cache (nixos-flake-overview-cache overview))
        (meta (nixos-flake-overview-meta overview))
        (inputs (nixos-flake-overview-inputs overview)))
    (append
     (list (cons "Flake" (nixos--reference-value ref)))
     (nixos--flake-metadata-details meta)
     (when-let* ((input-details (nixos--flake-input-details inputs)))
       (list (cons "Inputs" input-details)))
     (when-let* ((outputs (and (hash-table-p cache)
                               (> (hash-table-count cache) 0)
                               (nixos--flake-output-details cache ref))))
       (list (cons "Outputs" outputs))))))

(cl-defmethod nixos-detail-map ((overview nixos-flake-overview))
  "Return the detail map of OVERVIEW."
  (nixos--flake-overview-details overview))

(defun nixos--browse-imenu-index ()
  "Return an imenu index of the top-level fields and sections."
  (let (index)
    (magit-map-sections
     (lambda (section)
       (let ((value (oref section value)))
         (cond
          ((and (consp value) (= (length value) 1))
           (push (cons (substring-no-properties (format "%s" (car value)))
                       (oref section start))
                 index))
          ((eq (oref section type) 'commit)
           (push (cons "Revision" (oref section start)) index))))))
    (sort index (lambda (a b) (< (cdr a) (cdr b))))))


;;; Render skip

(defvar-local nixos--browse-rendered nil
  "The data of the last render of the current browse buffer.
Each display function compares it with the data that it receives,
so a refresh that fetched the same data keeps the buffer text, its
point, its folds and its overlays.")

(defmacro nixos--unless-rendered (key &rest body)
  "Compare KEY with the last render data and run BODY on a mismatch.
KEY names the kind and the data of the buffer.  KEY becomes the
data of the render when BODY runs.  `equal' compares the data
itself and ignores the text properties of a string, so a fetch
that returns the same JSON skips the render and keeps the point,
the folds and the overlays.

Call the macro around the whole render and not around one field.
It runs neither the `nixos--browse-setup' call nor the
buffer-local assignment, so a skipped render leaves them as they
were."
  (declare (indent 1))
  `(unless (equal ,key nixos--browse-rendered)
     ,@body
     (setq-local nixos--browse-rendered ,key)))

(defun nixos-browse-show-requisites ()
  "Open the store path of the current package in `nix-store-path-mode'.
This shows requisites, references, derivers, etc."
  (declare (modes nixos-browse-mode))
  (interactive)
  (unless (eq nixos--browse-type 'package)
    (user-error "Requisites view only available for packages"))
  (unless nixos--browse-out-path
    (user-error "No store path available for this package"))
  (require 'nix-store nil t)
  (if (fboundp 'nix-store-show-path)
      (nix-store-show-path nixos--browse-out-path)
    (user-error "Requires the nix-store-mode package; install nix-mode")))

(defun nixos-browse-copy-store-path ()
  "Copy the store path of the current package to the kill ring."
  (declare (modes nixos-browse-mode))
  (interactive)
  (unless (eq nixos--browse-type 'package)
    (user-error "Store path only available for packages"))
  (unless nixos--browse-out-path
    (user-error "No store path available for this package"))
  (kill-new nixos--browse-out-path)
  (message "Copied: %s" nixos--browse-out-path))


;;; Display helpers

(defun nixos--value-to-string (value)
  "Convert a parsed JSON VALUE to a human-readable string."
  (cond
   ((null value) nil)
   ((eq value :null) nil)
   ((stringp value) value)
   ((numberp value) (number-to-string value))
   ((memq value '(t :json-false))
    (if (eq value t) "true" "false"))
   ((or (hash-table-p value) (vectorp value))
    (json-serialize value))
   (t (prin1-to-string value))))

(defun nixos--search-url (template name)
  "Return the search URL that TEMPLATE builds for NAME.
TEMPLATE is one of the `nixos-*-search-url-template' defcustoms.
NAME is URL-encoded, so a name that carries `+', `&', `#' or a
space reaches search.nixos.org intact."
  (declare (pure t) (side-effect-free t))
  (format template (url-hexify-string name)))

(defun nixos-browse-search-url ()
  "Open the current option or package on search.nixos.org."
  (declare (modes nixos-browse-mode))
  (interactive)
  (when (eq nixos--browse-type 'flake)
    (user-error "Flake nodes are not on search.nixos.org"))
  (unless nixos--browse-name
    (user-error "No option or package in this buffer"))
  (browse-url (nixos--search-url (if (eq nixos--browse-type 'option)
                                    nixos-option-search-url-template
                                  nixos-package-search-url-template)
                                 nixos--browse-name)))

(defun nixos-browse-refresh (&rest _ignored)
  "Refresh the current browse buffer.
Optional IGNORED args accommodate `revert-buffer-function' calling
convention.  A render keeps the folds and the line of point, so the
refresh itself only fetches the data again."
  (declare (modes nixos-browse-mode))
  (interactive)
  (unless nixos--browse-name
    (user-error "Nothing to refresh"))
  (cl-case nixos--browse-type
    (option (nixos-option nixos--browse-name))
    (package (pcase nixos--browse-source
               (`(url . ,url) (nixos-package-url url))
               (`(local . ,dir)
                (let ((default-directory dir))
                  (nixos-package-local)))
               (_ (nixos-package nixos--browse-name))))
    (flake (let ((node (and nixos--flake-cache
                           (gethash nixos--browse-name nixos--flake-cache))))
             (if node
                 (nixos--display-flake node nixos--browse-flake-ref)
               (user-error "Flake node `%s' no longer cached"
                           nixos--browse-name))))
    (t (user-error "Unknown browse type %s" nixos--browse-type))))

(defun nixos--ensure-browse-mode ()
  "Enter `nixos-browse-mode' unless the current buffer already uses it.
Re-entering the mode would clear the section visibility state and drop
the folds of a reader."
  (unless (derived-mode-p 'nixos-browse-mode)
    (nixos-browse-mode)))

(defun nixos--install-detail-row (row)
  "Install ROW as `list-detail-row' and render its detail map."
  (setq-local list-detail-row row)
  (list-detail-render))

(defun nixos--display-option (option)
  "Create a formatted detail buffer for OPTION."
  (let* ((name (nixos-option-name option))
         (buf (get-buffer-create (format "*nixos-option %s*" name)))
         (key (list 'option option)))
    (with-current-buffer buf
      (nixos--unless-rendered key
        (nixos--ensure-browse-mode)
        (nixos--browse-setup 'option name)
        (nixos--install-detail-row
         (nixos-detail-row-create
          :key (list 'option name)
          :object option))
        ;; Point default-directory at the nixpkgs root so
        ;; embark-dwim / find-file-at-point can resolve relative
        ;; declaration paths like "nixos/modules/programs/htop.nix".
        (when-let* ((first (car (nixos-option-declarations option)))
                    (root (nixos--ensure-nixpkgs-root))
                    (full (expand-file-name first root))
                    ((file-exists-p full)))
          (setq default-directory root))))
    (pop-to-buffer buf nixos-display-buffer-action)))

(defun nixos--display-package (package)
  "Create a formatted detail buffer for PACKAGE.
Point `default-directory' at the store path when it exists, or at the
variable `temporary-file-directory' otherwise.  A non-nil origin of PACKAGE
keeps the renderer from pointing `default-directory' at the store
path, because the buffer is for a local project or a remote tarball
and not an installed Nix package."
  (let* ((name (nixos-package-name package))
         (source (nixos-package-source package))
         (out-path (nixos-package-out-path package))
         (position (nixos-package-position package))
         (buf (get-buffer-create (format "*nixos-package %s*" name)))
         (key (list 'package package)))
    (with-current-buffer buf
      (nixos--unless-rendered key
        (nixos--ensure-browse-mode)
        (nixos--browse-setup 'package name out-path source position)
        (when (null source)
          (setq default-directory
                (if (and out-path (file-directory-p out-path))
                    (file-name-as-directory out-path)
                  (file-name-as-directory temporary-file-directory))))
        (nixos--install-detail-row
         (nixos-detail-row-create
          :key (list 'package name)
          :object package))))
    (pop-to-buffer buf nixos-display-buffer-action)))


;;; Collections

(defvar nixos-option-history nil
  "History of the NixOS option prompts.")

(defvar nixos-package-history nil
  "History of the Nix package prompts.")

(defun nixos--display-option-named (name)
  "Display the NixOS option NAME or signal a `user-error'."
  (let ((option (gethash name (nixos--options-load))))
    (if option
        (nixos--display-option option)
      (user-error "Option `%s' not found" name))))

(defun nixos--display-package-named (name)
  "Display the Nix package NAME or signal a `user-error'."
  (if-let* ((package (nixos--package-meta name)))
      (nixos--display-package package)
    (if-let* ((package (nixos--package-from-cache name)))
        (nixos--display-package package)
      (user-error "Package `%s' not found" name))))

(defun nixos--option-collection ()
  "Return the `list-collection' of NixOS options."
  (list-collection-create
   :name 'nixos-option
   :category 'nixos-option
   :history 'nixos-option-history
   :rows (lambda (_context)
           (hash-table-keys (nixos--options-load)))
   :label (lambda (row _context) row)
   :annotation (lambda (row _context) (nixos--option-annotate row))
   :resolve (lambda (input _context) input)
   :visit (lambda (row _context) (nixos--display-option-named row))
   :open (lambda (context)
           (funcall 'nixos-browse-options--open context))))

(defun nixos--package-collection ()
  "Return the `list-collection' of Nix packages."
  (list-collection-create
   :name 'nixos-package
   :category 'nixos-package
   :history 'nixos-package-history
   :rows (lambda (_context)
           (nixos--packages-load)
           nixos--packages-keys)
   :label (lambda (row _context) row)
   :annotation (lambda (row _context) (nixos--package-annotate row))
   :resolve (lambda (input _context) input)
   :visit (lambda (row _context) (nixos--display-package-named row))
   :open (lambda (context)
           (funcall 'nixos-browse-packages--open context))))

;;; Flakes

(defun nixos--flake-node-with-ref (node ref)
  "Return NODE with its flake reference set to REF."
  (if (equal ref (nixos-flake-node-ref node))
      node
    (nixos-flake-node-create
     :path (nixos-flake-node-path node)
     :type (nixos-flake-node-type node)
     :name (nixos-flake-node-name node)
     :description (nixos-flake-node-description node)
     :ref ref)))

(defun nixos--display-flake (node &optional ref)
  "Create a formatted detail buffer for flake NODE.
REF overrides the flake reference of NODE when non-nil.

Only the data that `flake show --json' emits is shown: the node
type, full path, the derivation name and a description.  There is
no store path, so the requisites view and copy-store-path actions
are unavailable here."
  (let* ((node (nixos--flake-node-with-ref
                node (or ref (nixos-flake-node-ref node))))
         (path (nixos-flake-node-path node))
         (buf (get-buffer-create (format "*nixos-flake %s*" path)))
         (key (list 'flake node)))
    (with-current-buffer buf
      (nixos--unless-rendered key
        (nixos--ensure-browse-mode)
        (nixos--browse-setup 'flake path)
        (setq-local nixos--browse-flake-ref
                    (nixos-flake-node-ref node))
        (nixos--install-detail-row
         (nixos-detail-row-create
          :key (list 'flake path)
          :object node))))
    (pop-to-buffer buf nixos-display-buffer-action)))

(defun nixos--flake-leaf-p (node)
  "Return non-nil if NODE is a flake show leaf.
A leaf is a hash table carrying a \"type\" key; intermediate
grouping attrsets and empty system subtrees do not."
  (declare (pure t) (side-effect-free t))
  (and (hash-table-p node) (gethash "type" node)))

(defun nixos--flake-flatten (json &optional ref)
  "Flatten `nix flake show --json' JSON into a path-keyed hash table.
JSON is the parsed top-level hash table.  Returns a hash table
mapping full dotted paths (e.g. \"packages.x86_64-linux.hello\")
to `nixos-flake-node' objects.  REF is stored on every node.

Recurses through every attrset: top-level output attrs, the
optional system level, and any deeper grouping.  A node is a leaf
iff it carries a \"type\" key; nodes without one are descended
into rather than shown."
  (declare (pure t) (side-effect-free t))
  (let ((table (make-hash-table :test 'equal)))
    (cl-labels ((walk (path node)
                  (cond
                   ((vectorp node)
                    (dotimes (i (length node))
                      (walk path (aref node i))))
                   ((hash-table-p node)
                    (if (nixos--flake-leaf-p node)
                        (puthash path
                                 (nixos--flake-node-from-json path node ref)
                                 table)
                      (maphash
                       (lambda (key child)
                         (let ((seg (if (stringp key) key (prin1-to-string key))))
                           (walk (if (string-empty-p path)
                                     seg
                                   (concat path "." seg))
                                 child)))
                       node))))))
      (walk "" json))
    table))

(defun nixos--call-flake-show (ref)
  "Run `nix flake show --json' for REF, return (JSON . ERROR).
JSON is the parsed hash table on success; ERROR is the stderr on
failure.  Returns nil entirely if the `nix' executable is missing.
REF is passed through `expand-file-name' so a leading `~' resolves
before `nix' sees it (Nix does not expand `~' in flake refs)."
  (nixos--call-nix-json
   (list "flake" "show" "--json"
         (if (string-prefix-p "~" ref) (expand-file-name ref) ref))))

(defun nixos--call-flake-metadata (ref)
  "Run `nix flake metadata --json' for REF, return (DATA . ERROR).
DATA is the parsed hash table on success; ERROR is the stderr on
failure.  Returns nil entirely if the `nix' executable is missing.
Unlike `nixos--call-flake-show', this needs no evaluation and
provides flake-level fields (description, path, url, revision,
lastModified, inputs)."
  (nixos--call-nix-json
   (list "flake" "metadata" "--json"
         (if (string-prefix-p "~" ref) (expand-file-name ref) ref))))

(defconst nixos--flake-package-paths-expr
  "ps: builtins.mapAttrs
    (name: value:
      let out = builtins.tryEval
                  (if builtins.isAttrs value
                   then (value.outPath or null)
                   else null);
          path = if out.success then out.value else null;
      in if builtins.isString path
            && builtins.substring 0 11 path == \"/nix/store/\"
         then { path = path; }
         else { failed = true; })
    ps"
  "Nix expression that reads the store path of every package of a flake.
The expression maps over the `packages.<system>' set.  The `or'
default catches the missing `outPath' of an attribute that is no
derivation, and `builtins.tryEval' catches the throw of one attribute
alone, so one broken package never drops the others.  An attribute
that evaluates to no store path fails the same way.  No attribute is
built.")

(defun nixos--call-nix-json (args)
  "Run the `nix' executable with ARGS, return (JSON . STDERR).
JSON is the parsed hash table on success and nil on failure, where
STDERR holds the error output.  Stderr goes to a temp file, because
`call-process' kills a buffer that it writes to when the exit code is
non-zero.  Return nil entirely when the `nix' executable is missing."
  (condition-case err
      (let* ((stderr-file (make-temp-file "nixos-nix-stderr-"))
             (arguments (append (list nix-executable nil (list t stderr-file) nil
                                      "--extra-experimental-features"
                                      "nix-command flakes")
                                args)))
        (unwind-protect
            (with-temp-buffer
              (let ((exit-code (apply #'call-process arguments)))
                (if (zerop exit-code)
                    (condition-case err
                        (cons (progn
                                (goto-char (point-min))
                                (json-parse-buffer))
                              "")
                      (error
                       (cons nil (format "Cannot read the JSON output: %s"
                                         (error-message-string err)))))
                  (cons nil (with-temp-buffer
                              (insert-file-contents stderr-file)
                              (buffer-string))))))
          (delete-file stderr-file)))
    (file-missing (ignore err) nil)))

(defun nixos--flake-package-table (json)
  "Return the package table of the parsed flake JSON.
JSON is the output of `nixos--flake-package-paths-expr'.  The answer
maps a package name to its store path, or to nil when the package
failed to evaluate."
  (declare (side-effect-free t))
  (let ((table (make-hash-table :test 'equal)))
    (when (hash-table-p json)
      (maphash (lambda (name value)
                 (puthash name
                          (and (hash-table-p value) (gethash "path" value))
                          table))
               json))
    table))

(defun nixos-system ()
  "Return the Nix system name of this host, such as \"x86_64-linux\".
Derive the name from `system-configuration', so the answer costs no
`nix' call.  Signal a `user-error' for a host that Nix names
otherwise."
  (declare (side-effect-free t))
  (let ((arch (car (split-string system-configuration "-")))
        (os (cond ((string-search "linux" system-configuration) "linux")
                  ((string-search "darwin" system-configuration) "darwin")
                  (t (user-error "No Nix system name for %s"
                                 system-configuration)))))
    (concat arch "-" os)))

(defun nixos-flake-package-paths (ref &optional system)
  "Return the store path of every package that flake REF declares.
REF names a flake as `nix eval' reads one: a directory or a flake
reference without a fragment.  SYSTEM defaults to `nixos-system'.

The answer is (TABLE . STDERR).  TABLE maps a package name to the
store path that its build would produce, or to nil for a package that
failed to evaluate.  STDERR holds the error output of the whole flake,
and it is empty when TABLE is complete.  A package that throws, that
holds no `outPath' or that is no derivation fails alone, so one broken
package never drops the others.

Nothing is built.  The store path of a package that no build reached
describes no file on the disk yet.  Return nil entirely when the
`nix' executable is missing."
  (let ((result
         (nixos--call-nix-json
          (list "eval" "--json" "--no-write-lock-file"
                (concat (if (string-prefix-p "~" ref)
                            (expand-file-name ref)
                          ref)
                        "#packages." (or system (nixos-system)))
                "--apply" nixos--flake-package-paths-expr))))
    (when result
      (cons (nixos--flake-package-table (car result)) (cdr result)))))

(defvar-keymap nixos-flake-overview-mode-map
  :doc "Keymap for `nixos--display-flake-overview' buffers."
  :parent nixos-browse-mode-map
  "RET" #'nixos-flake-visit-output)

(defun nixos-flake-visit-output ()
  "Open the typed value at point in a flake overview.
An output line carries a `list-link' value, and metadata fields and
input sources carry `url', `list-path' and `nixos-commit' values."
  (declare (modes nixos-browse-mode))
  (interactive)
  (let ((value (list-value-at-point)))
    (unless value
      (user-error "No typed value at point"))
    (list-value-visit value)))

(defun nixos--abbreviate-path (path)
  "Abbreviate a filesystem PATH for display, or return it unchanged.
Only absolute local paths (starting with a slash or a tilde) are sent
through `abbreviate-file-name'; URLs and flake references such as
\"github:...\" are left untouched."
  (if (and (stringp path) (string-match-p "\\`[/~]" path))
      (abbreviate-file-name path)
    path))

(defun nixos--flake-overview-refresh (&rest _ignored)
  "Refresh the flake overview buffer.
Optional IGNORED args accommodate `revert-buffer-function' calling
convention.  A refresh runs `nix flake show' again on the reference
of the buffer, and the render keeps the folds of the reader and the
line of point."
  (declare (modes nixos-browse-mode))
  (interactive)
  (let ((ref nixos--browse-flake-ref))
    (unless ref
      (user-error "No flake reference in this buffer"))
    (nixos-flake ref)))

(defun nixos--display-flake-overview (overview)
  "Create a whole-flake detail buffer for OVERVIEW.
OVERVIEW is a `nixos-flake-overview'.  Pressing RET (or clicking)
on a line opens the node's detail buffer via
`nixos--display-flake'."
  (let* ((ref (nixos-flake-overview-ref overview))
         (buf-name (format "*nixos-flake %s*"
                           (nixos--abbreviate-path ref)))
         (buf (get-buffer-create buf-name))
         (key (list 'flake-overview overview)))
    (with-current-buffer buf
      (nixos--unless-rendered key
        (nixos--ensure-browse-mode)
        (use-local-map nixos-flake-overview-mode-map)
        ;; The overview buffer is not bookmarkable (node-only bookmarks),
        ;; and regenerating it re-runs `nix flake show' on the ref.
        (setq-local bookmark-make-record-function nil)
        (setq-local revert-buffer-function #'nixos--flake-overview-refresh)
        (nixos--browse-setup 'flake ref)
        (when-let* ((directory
                     (nixos--flake-commit-directory
                      (nixos-flake-overview-meta overview)))
                    ((file-directory-p directory)))
          (setq-local default-directory
                      (file-name-as-directory directory)))
        (setq-local nixos--flake-input-indent
                    (default-value 'list-detail-indent))
        (setq-local list-detail-indent 0)
        (setq-local nixos--browse-flake-ref ref)
        (setq-local nixos--browse-name ref)
        (nixos--install-detail-row
         (nixos-detail-row-create
          :key (list 'flake-overview ref)
          :object overview))))
    (pop-to-buffer buf nixos-display-buffer-action)))

;;;###autoload
(defun nixos-flake (&optional flake-ref)
  "Show the outputs of a Nix flake in a detail buffer.
Runs `nix flake show --json' on FLAKE-REF and presents a whole-flake
overview: the reference plus a clickable list of every leaf node,
such as derivations, apps, NixOS configurations and templates, with
its full dotted path.  Pressing \[nixos-flake-visit-output] or clicking
on a node opens that node's detail buffer.

Called interactively without a prefix, FLAKE-REF defaults to the
project root when it is a flake (contains flake.nix); otherwise it
is prompted for.  With \[universal-argument] it is always prompted
for, defaulting to the current directory.

When FLAKE-REF is non-nil it is used directly (as a programmatic
argument or from a bookmark)."
  (interactive "P")
  (let* ((ref (cond
               ((stringp flake-ref) flake-ref)
               (flake-ref (nixos--read-flake-ref))
               ((nixos--project-flake-ref))
               (t (nixos--read-flake-ref))))
         (ref (if (string-prefix-p "~" ref) (expand-file-name ref) ref)))
    (let ((show (nixos--call-flake-show ref)))
      (cond
       ((and (consp show) (car show))
        (let* ((json (car show))
               (cache (nixos--flake-flatten json ref))
               (meta (car (nixos--call-flake-metadata ref))))
          (setq nixos--flake-cache cache
                nixos--flake-ref ref)
          (nixos--display-flake-overview
           (nixos--make-flake-overview ref cache meta))))
       ((consp show)
        (user-error "Flake show failed:\n%s" (cdr show)))
       (t (user-error "`nix' executable not found (check `nix-executable')"))))))

(defun nixos--read-flake-ref ()
  "Prompt for a flake reference, defaulting to the current directory."
  (let ((r (read-string "nix flake show> " default-directory)))
    (if (string-prefix-p "~" r) (expand-file-name r) r)))

(defun nixos--project-flake-ref ()
  "Return the project root when it is a flake, else nil.
The root is the directory returned by `project-current' (via
`project-root'); it qualifies only when it contains a flake.nix."
  (let ((root (and (fboundp 'project-current)
                   (fboundp 'project-root)
                   (let ((pr (project-current t)))
                     (and pr (project-root pr))))))
    (when root
      (let ((flake-file (expand-file-name "flake.nix" root)))
        (when (file-exists-p flake-file)
          root)))))


;;; Bookmarks

(defconst nixos--package-expr-tail
  (concat
   "  depInfo = deps: map (d:"
   "    { name = d.pname or d.name or \"unknown\";"
   "      storePath = d.outPath;"
   "    }) deps;"
   " in [ pkg.meta pkg.outPath pkg.version"
   "     (depInfo (pkg.buildInputs or []))"
   "     (depInfo (pkg.nativeBuildInputs or []))"
   "     (pkg.pname or \"\")"
   "     (pkg.src.meta.homepage or pkg.src.url or \"\")"
   "     (pkg.meta.position or \"\") ]")
  "Tail of a nix-instantiate expression that extracts one package.
The value yields a JSON array of the metadata, the store path, the
version, the build inputs, the native build inputs, the pname, the
homepage URL and the source position.  Shared by the nixpkgs, the
local and the URL package paths.

The expression emits an array and not an attrset.  Nix treats an
attrset key named `outPath' as the value of the attrset itself, so
a mixed attrset collapses under `--strict' and a dependency uses
`storePath'.  The trap shows up only under `--strict'.")

(defun nixos--parse-package-result (result)
  "Parse the JSON RESULT vector from nix-instantiate into an alist.
RESULT is the parsed JSON vector:
  [meta outPath version buildInputs nativeBuildInputs pname repository]
Returns a cons cell (ALIST . \"\") on success, or (nil . ERROR-MSG)."
  (declare (pure t) (side-effect-free t))
  (if (not (vectorp result))
      (cons nil (format "Unexpected JSON type (expected array): %S" result))
    (let ((meta (and (>= (length result) 1) (aref result 0)))
          (out (and (>= (length result) 2) (aref result 1)))
          (ver (and (>= (length result) 3) (aref result 2)))
          (build (and (>= (length result) 4) (aref result 3)))
          (native (and (>= (length result) 5) (aref result 4)))
          (pname (and (>= (length result) 6) (aref result 5)))
          (repo (and (>= (length result) 7) (aref result 6)))
          (pos (and (>= (length result) 8) (aref result 7))))
      (cons (list (cons 'meta (and meta (not (eq meta :null)) meta))
                  (cons 'outPath (and out (not (eq out :null)) out))
                  (cons 'version (and ver (not (eq ver :null)) ver))
                  (cons 'buildInputs (and build (vectorp build) (not (eq build :null)) build))
                  (cons 'nativeBuildInputs (and native (vectorp native) (not (eq native :null)) native))
                  (cons 'pname (and pname (not (eq pname :json-false)) pname))
                  (cons 'repository (and repo (not (eq repo :json-false)) (not (string-empty-p repo)) repo))
                  (cons 'position (and pos (not (eq pos :json-false)) (not (string-empty-p pos)) pos)))
            ""))))

(defun nixos--call-nix-package-expr (expr &rest extra-args)
  "Call nix-instantiate with EXPR and EXTRA-ARGS, return (RESULT . STDERR).
EXTRA-ARGS are passed directly to `call-process' before \"-E\".

Stderr goes to a temp file and not to a buffer: `call-process' with
a buffer as the stderr destination kills that buffer on a non-zero
exit in Emacs 31, and the next read signals `stringp, #<killed
buffer>'.

Returns a cons cell (ALIST . STDERR): on success ALIST is the
parsed package alist and STDERR is an empty string.  On failure
ALIST is nil and STDERR contains the error output.  Returns nil
entirely if nix-instantiate is unavailable."
  (condition-case err
      (let* ((stderr-file (make-temp-file "nixos-stderr-"))
             (args (append (list nix-instantiate-executable nil (list t stderr-file) nil)
                           extra-args
                           (list "--strict" "--json" "--eval" "-E" expr))))
        (unwind-protect
            (with-temp-buffer
              (let ((exit-code (apply 'call-process args)))
                (if (zerop exit-code)
                    (progn
                      (goto-char (point-min))
                      (nixos--parse-package-result (json-parse-buffer)))
                  (cons nil (with-temp-buffer
                              (insert-file-contents stderr-file)
                              (buffer-string))))))
          (delete-file stderr-file)))
    (file-missing (ignore err) nil)))

(defun nixos--call-nix-url-expr (url)
  "Call nix-instantiate with a tarball URL, return (RESULT . STDERR).
Downloads the tarball at URL via builtins.fetchTarball, imports
it with pkgs.callPackage, and extracts package metadata.

Uses --impure since the tarball is fetched without a pinned hash.
Returns the same format as `nixos--call-nix-package-expr'."
  (nixos--call-nix-package-expr
   (concat "{url}: let"
           "  pkgs = import <nixpkgs> {};"
           "  pkg = pkgs.callPackage"
           "    (builtins.fetchTarball url) {};"
           nixos--package-expr-tail)
   "--impure" "--argstr" "url" url))

(defun nixos--package-meta (package-name)
  "Fetch metadata, outPath, version and build deps for PACKAGE-NAME.
Returns a `nixos-package' object, or nil if nix-instantiate is not
available.

Results are memoized: since Nix store paths are immutable, the
metadata for a given package is stable forever."
  (unless nixos--package-meta-cache
    (setq nixos--package-meta-cache (make-hash-table :test 'equal)))
  (with-memoization (gethash package-name nixos--package-meta-cache)
    (when-let* ((info (car (nixos--call-nix-package-expr
                            (concat "{cand}: let"
                                    "  pkgs = import <nixpkgs> {};"
                                    "  segments = builtins.filter builtins.isString"
                                    "    (builtins.split \"\\\\.\" cand);"
                                    "  pkg = builtins.foldl' (s: seg:"
                                    "    builtins.getAttr seg s) pkgs segments;"
                                    nixos--package-expr-tail)
                            "--argstr" "cand" package-name))))
      (nixos-package-from-info package-name info))))


;;; Bookmarks

(defvar nixos--browse-name-list)
(defvar nixos--browse-name-prefix)

(defun nixos--browse-table-bookmark-make-record ()
  "Create a bookmark record for the current browse-table buffer.
Intended for use as `bookmark-make-record-function' in
`nixos-browse-options-mode' and `nixos-browse-packages-mode'."
  (let* ((type (cond ((derived-mode-p 'nixos-browse-options-mode) 'option)
                     ((derived-mode-p 'nixos-browse-packages-mode) 'package)
                     (t 'package)))
         (label (pcase type
                  ('option "option search")
                  ('package "package search")))
         (name-prefix nixos--browse-name-prefix))
    `(,(format "NixOS %s: %s" label (or name-prefix "all"))
      (type . ,type)
      (name-prefix . ,name-prefix)
      (sort-key . ,(list-mode-sort-key))
      (handler . nixos--bookmark-jump))))

(defun nixos--browse-table-restore-state (bookmark)
  "Restore the sort key that BOOKMARK holds.
A sort key that names no sortable column is ignored, so an old
bookmark still opens.  The table reprints only when the sort lands."
  (let ((sort-key (alist-get 'sort-key bookmark)))
    (when (and (derived-mode-p 'list-mode) (assq 'sort-key bookmark))
      (ignore-errors
        (list-mode-set-sort (car-safe sort-key) (cdr-safe sort-key))))))

(defun nixos--bookmark-make-record ()
  "Create a bookmark record for the current browse buffer.
Intended for use as `bookmark-make-record-function'."
  (unless nixos--browse-name
    (user-error "No option or package to bookmark"))
  `(,(format "NixOS %s: %s"
             (pcase nixos--browse-type
               ('option "option")
               ('package "package")
               ('flake "flake"))
             nixos--browse-name)
    (type . ,nixos--browse-type)
    (name . ,nixos--browse-name)
    (handler . nixos--bookmark-jump)
    (source . ,(if (eq nixos--browse-type 'flake)
                   nixos--browse-flake-ref
                 nixos--browse-source))))

;;;###autoload
(defun nixos--bookmark-jump (bookmark)
  "Restore a nixos BOOKMARK.
Called by the bookmark system."
  (let ((type (alist-get 'type bookmark))
        (name (alist-get 'name bookmark))
        (name-prefix (alist-get 'name-prefix bookmark)))
    (if (assq 'name-prefix bookmark)
        ;; Table (search) bookmark — re-derive filtered name-list
        ;; from current cache, so new results appear on reopen.
        (cl-case type
          (option (nixos-browse-options
                   (and name-prefix
                        (nixos--search-names-or-error 'option name-prefix))
                   name-prefix)
                  (nixos--browse-table-restore-state bookmark))
          (package (nixos-browse-packages
                    (and name-prefix
                         (nixos--search-names-or-error 'package name-prefix))
                    name-prefix)
                   (nixos--browse-table-restore-state bookmark))
          (t (user-error "Unknown bookmark type %s" type)))
      ;; Detail bookmark.
      (cl-case type
        (option (nixos-option name))
        (package (pcase (alist-get 'source bookmark)
                   (`(url . ,url) (nixos-package-url url))
                   (`(local . ,dir)
                    (let ((default-directory dir))
                      (nixos-package-local)))
                   (_ (nixos-package name))))
        (flake (let* ((ref (alist-get 'source bookmark))
                      (node (and nixos--flake-cache
                                 (gethash name nixos--flake-cache))))
                 (unless node
                   (let ((json (and ref (car (nixos--call-flake-show ref)))))
                     (when (hash-table-p json)
                       (let ((cache (nixos--flake-flatten json ref)))
                         (setq node (gethash name cache))))))
                 (if node
                     (nixos--display-flake node ref)
                   (user-error "Flake node `%s' not found" name))))
        (t (user-error "Unknown bookmark type %s" type))))))


;;; Interactive commands

;;;###autoload
(defun nixos-option (&optional option-name)
  "Browse NixOS options, then display the selected one.
When called interactively, prompt with completion.  When
OPTION-NAME is provided non-interactively, display that option
directly."
  (interactive)
  (if option-name
      (nixos--display-option-named option-name)
    (list-collection-display (nixos--option-collection)
                             "nixos-option> ")))


;;;###autoload
(defun nixos-package (&optional package-name)
  "Browse Nix packages, then display the selected one.
When called interactively, prompt with completion.  When
PACKAGE-NAME is provided non-interactively, display that package
directly.

Package metadata (including the store path for requisites view)
is obtained from `nix-instantiate' when available; otherwise the
contents of `nixos-search-json-file' are shown."
  (interactive)
  (if package-name
      (nixos--display-package-named package-name)
    (list-collection-display (nixos--package-collection)
                             "nix-pkg> ")))


;;;###autoload
(defun nixos-package-local ()
  "Display the Nix package defined by ./default.nix in `default-directory'.
Evaluates with `pkgs.callPackage ./default.nix {}'.

No memoization — intended for local development where
`default.nix' changes between invocations."
  (interactive)
  (let* ((full-dir (expand-file-name default-directory))
         (display-name (abbreviate-file-name full-dir))
         (default-directory full-dir))
    (unless (file-exists-p "default.nix")
      (user-error "No default.nix in %s" display-name))
    (message "Evaluating %sdefault.nix..." display-name)
    (pcase-let ((`(,info . ,stderr)
                 (nixos--call-nix-package-expr
                  (concat "let"
                          "  pkgs = import <nixpkgs> {};"
                          "  pkg = pkgs.callPackage ./default.nix {};"
                          nixos--package-expr-tail))))
      (if info
          (nixos--display-package
           (nixos-package-from-info
            (or (alist-get 'pname info) display-name)
            info (cons 'local full-dir)))
        (user-error "%sdefault.nix:\n%s" display-name stderr)))))

;;;###autoload
(defun nixos-package-url (url)
  "Display the Nix package defined by a tarball at URL.
Downloads and evaluates the tarball via
`builtins.fetchTarball' + `pkgs.callPackage'.

Only point this at URLs you trust: evaluation uses --impure, so
the tarball's Nix code can read local files and environment
variables, and trigger import-from-derivation builds.

No memoization — intended for remote development where the
tarball may change between invocations."
  (interactive "sNix package URL: ")
  (let ((display-name (file-name-base (file-name-sans-extension (url-unhex-string url)))))
    (message "Evaluating %s..." url)
    (pcase-let ((`(,info . ,stderr)
                 (nixos--call-nix-url-expr url)))
      (if info
          (nixos--display-package
           (nixos-package-from-info
            (or (alist-get 'pname info) display-name)
            info (cons 'url url)))
        (user-error "URL %s:\n%s" url stderr)))))


;;; Thing-At-Point

(defconst nixos--id-chars "-A-Za-z0-9_'."
  "Character set of a dotted NixOS identifier, in `skip-chars' syntax.
A hyphen first stays literal, both for `skip-chars-forward' and inside
the bracket expressions of `nixos--dotted-identifier-re'.  Shared by
that regexp and `nixos--option-bounds'.")

(defconst nixos--dotted-identifier-re
  (concat "\\`[" nixos--id-chars "]+\\.[" nixos--id-chars "]*\\'")
  "Regexp matching a dotted NixOS option or package identifier.
Must contain at least one dot and match Nix identifier rules.")

(defun nixos--option-at-point ()
  "Return the NixOS option reference around point, or nil.
Works in `nix-mode' buffers when point is on a dotted
identifier like \"services.postgresql.enable\"."
  (when (derived-mode-p 'nix-mode)
    (let ((bounds (nixos--option-bounds)))
      (when bounds
        (buffer-substring-no-properties (car bounds) (cdr bounds))))))

(defun nixos--option-bounds ()
  "Return the bounds of a NixOS option reference around point."
  (when (derived-mode-p 'nix-mode)
    (let* ((p (point))
           start end)
      (save-excursion
        ;; Scan backward to the start.
        (skip-chars-backward nixos--id-chars)
        (setq start (point))
        ;; Scan forward to the end.
        (goto-char p)
        (skip-chars-forward nixos--id-chars)
        (setq end (point))
        (when (and (> end start)
                   (string-match-p nixos--dotted-identifier-re
                                   (buffer-substring-no-properties start end)))
          (cons start end))))))

(put 'nixos-option 'bounds-of-thing-at-point #'nixos--option-bounds)
(put 'nixos-option 'thing-at-point #'nixos--option-at-point)

;;;###autoload
(defun nixos-thing-at-point-setup ()
  "Enable `thingatpt' integration for `nixos-option' in the current buffer.
Add this to `nix-mode-hook' for automatic setup:

  (add-hook \\='nix-mode-hook #\\='nixos-thing-at-point-setup)"
  (declare (modes nix-mode))
  (interactive)
  (setq-local thing-at-point-provider-alist
              (cons '(nixos-option . nixos--option-at-point)
                    thing-at-point-provider-alist)))


(defvar-local nixos--browse-name-list nil
  "Buffer-local list of item names that the browse buffer is filtered to.
When nil, all items are shown.  Set by browse-table commands
and used by refresh to preserve the filter.")
(put 'nixos--browse-name-list 'permanent-local t)

(defvar-local nixos--browse-name-prefix nil
  "Buffer-local search term used for naming the browse buffer.
When non-nil, the buffer name includes this term (e.g.
\"*Nix Packages: htop*\").  Used by bookmarks to recreate
the buffer with the original name.")
(put 'nixos--browse-name-prefix 'permanent-local t)


;;; Browse table rows

(defconst nixos--browse-table-mouse-help
  "mouse-2: open in another window, mouse-3: menu"
  "Help text that every table row carries.")

(cl-defstruct (nixos-table-row (:include list-row))
  "One row of a nixos browse table.
NAME is the entry name, which is also the row key and the first
cell.  CELLS holds the printed cells, the name first.  VISIT is the
command that opens the detail buffer of the row."
  name
  cells
  visit)

(cl-defmethod list-row-key ((row nixos-table-row))
  "Return the key of ROW, which is its name."
  (nixos-table-row-name row))

(cl-defmethod list-row-cells ((row nixos-table-row) _columns)
  "Return the cells of ROW."
  (nixos-table-row-cells row))

(cl-defmethod list-row-visit ((row nixos-table-row))
  "Display the detail buffer of ROW."
  (funcall (nixos-table-row-visit row) (nixos-table-row-name row)))

(cl-defmethod list-row-help-echo ((_row nixos-table-row))
  "Return the mouse help that every nixos table row carries."
  nixos--browse-table-mouse-help)

(cl-defmethod list-row-mouse-face ((_row nixos-table-row))
  "Return the face that marks the name cell of a nixos table row."
  'highlight)

(defvar-local nixos--browse-table-type nil
  "Type of the entries in this table buffer: `option' or `package'.
The table modes set it, and the export commands read it.")

(defvar-local nixos--browse-table-rows-function nil
  "Function that builds the rows of this buffer.
It takes the buffer-local name-list filter, so a refresh keeps the
filter, and it answers a list of `nixos-table-row'.  The table modes
set it.")

(defun nixos--browse-table-refresh ()
  "Read the rows of this table from its filter and print them.
`revert-buffer' reaches this through `list-mode-refresh-function',
so `g' keeps the filter.  A list of rows that compares `equal' to
the printed one reprints nothing."
  (when nixos--browse-table-rows-function
    (list-mode-set-rows
     (funcall nixos--browse-table-rows-function nixos--browse-name-list))))

(defconst nixos--option-group-other "(top level)"
  "Group title for an option name without a dot.")

(defun nixos--option-group-name (name)
  "Return the table group of option NAME.
The group is the first dotted segment, so \"services.nginx.enable\"
lands under \"services\".  A name without a dot gets its own group."
  (declare (pure t) (side-effect-free t))
  (if-let* ((dot (string-search "." name)))
      (substring name 0 dot)
    nixos--option-group-other))

(defun nixos--group-entries (entries group-function)
  "Split ENTRIES into the groups of variable `tabulated-list-groups'.
ENTRIES has the shape of `tabulated-list-entries'.  GROUP-FUNCTION
takes an entry ID and returns a group name.  Groups follow group
name order, and the entries of a group keep the order of the walk,
which already sorted them."
  (declare (pure t) (side-effect-free t))
  (let ((buckets (make-hash-table :test #'equal))
        names)
    (dolist (entry entries)
      (let ((group (funcall group-function (car entry))))
        (unless (gethash group buckets)
          (push group names)
          (puthash group nil buckets))
        (puthash group (cons entry (gethash group buckets)) buckets)))
    (mapcar (lambda (group)
              (cons (nixos--propertize group 'nixos-field-label)
                    (nreverse (gethash group buckets))))
            (sort names #'string<))))

(defun nixos--browse-table-cell-text (cell)
  "Return table CELL as a plain string.
A cell holds a string or a cons of a label and button properties."
  (declare (pure t) (side-effect-free t))
  (cond ((stringp cell) (substring-no-properties cell))
        ((consp cell) (format "%s" (car cell)))
        (t "")))

(defun nixos--package-version-lessp (a b)
  "Return non-nil when the version of row A sorts before row B.
The Version column is the second cell of the row, and it compares
versions here instead of the strings it prints, so \"1.9\" lands
before \"1.10\".  An entry without a version sorts after one that
has a version.  Fall back to `string<' when `version<' rejects a
value."
  (declare (pure t) (side-effect-free t))
  (let ((a-version (nixos--browse-table-cell-text
                    (aref (nixos-table-row-cells a) 1)))
        (b-version (nixos--browse-table-cell-text
                    (aref (nixos-table-row-cells b) 1))))
    (cond ((and (string-empty-p a-version) (string-empty-p b-version)) nil)
          ((string-empty-p a-version) nil)
          ((string-empty-p b-version) t)
          (t (condition-case nil
                 (version< a-version b-version)
               (error (string< a-version b-version)))))))

(defun nixos--browse-table-row-at-event (event)
  "Return the row of the table line under the mouse click EVENT.
The answer comes from the clicked window, so a click in an option
table opens an option even when another table holds the selection."
  (let* ((start (event-start event))
         (window (posn-window start))
         (position (posn-point start)))
    (when (and (windowp window) (integer-or-marker-p position))
      (with-current-buffer (window-buffer window)
        (save-excursion
          (goto-char position)
          (list-mode-row-at-point))))))

(defun nixos--browse-table-display (row action)
  "Display the detail buffer of table ROW with display ACTION."
  (unless (and (derived-mode-p 'list-mode)
               nixos--browse-table-rows-function)
    (user-error "Not a nixos table buffer"))
  (unless row
    (user-error "No entry on this line"))
  (let ((nixos-display-buffer-action action))
    (list-row-visit row)))

(defun nixos-browse-table-other-window ()
  "Open the detail buffer of the entry at point in another window."
  (declare (modes nixos-browse-options-mode nixos-browse-packages-mode))
  (interactive)
  (nixos--browse-table-display (list-mode-row-at-point)
                              #'display-buffer-other-window))

(defun nixos-browse-table-other-window-mouse (event)
  "Open the table row under the mouse click EVENT in another window.
A click does not select its window, so the command reads the table
mode of the clicked buffer and not of the current one."
  (declare (modes nixos-browse-options-mode nixos-browse-packages-mode))
  (interactive "e")
  (let* ((start (event-start event))
         (window (posn-window start))
         (row (nixos--browse-table-row-at-event event)))
    (unless (and (windowp window) row)
      (user-error "No entry under the mouse"))
    (with-current-buffer (window-buffer window)
      (nixos--browse-table-display row #'display-buffer-other-window))))

(defun nixos-browse-table-copy-name ()
  "Copy the name of the table entry at point to the kill ring."
  (declare (modes nixos-browse-options-mode nixos-browse-packages-mode))
  (interactive)
  (let ((name (or (list-mode-key-at-point)
                  (user-error "No entry on this line"))))
    (kill-new name)
    (message "Copied %s" name)))

(defun nixos--browse-table-rows ()
  "Return the printed rows of this table in display order.
Each row is a cons of its name and its cells, the name first, so an
export reads the name alone or every cell.  A group header line holds
no key, so it adds no row, and the order is the one on screen: the
walk sorts the rows, then the variable `tabulated-list-groups'
regroups them for the print."
  (let ((row-of (make-hash-table :test #'equal)))
    (dolist (printed (list-mode-visible-rows))
      (let ((row (car printed)))
        (puthash (list-row-key row) row row-of)))
    (save-excursion
      (goto-char (point-min))
      (let (rows)
        (while (not (eobp))
          (when-let* ((row (gethash (tabulated-list-get-id) row-of)))
            (push (cons (nixos-table-row-name row)
                        (nixos-table-row-cells row))
                  rows))
          (forward-line 1))
        (nreverse rows)))))

(defun nixos--export-cell (cell)
  "Return table CELL as one line of plain text.
A cell holds a string or a cons of a label and button properties.
The face of a cell goes away with the properties."
  (declare (pure t) (side-effect-free t))
  (let ((text (cond ((stringp cell) cell)
                    ((consp cell) (format "%s" (car cell)))
                    (t ""))))
    (string-trim
     (replace-regexp-in-string "[ \t\n\r]+" " "
                               (nixos--browse-table-cell-text text)))))

(defun nixos--export-markdown (rows)
  "Return ROWS as a Markdown table.
ROWS comes from `nixos--browse-table-rows'.  The header names the
columns of `tabulated-list-format'.  A pipe inside a cell is
escaped, so the table keeps its shape."
  (let* ((labels (mapcar (lambda (column)
                           (nixos--export-cell
                            (if (consp column) (car column) column)))
                         (append tabulated-list-format nil)))
         (line (lambda (cells)
                 (concat "| "
                         (mapconcat (lambda (text)
                                      (string-replace "|" "\\|" text))
                                    cells " | ")
                         " |")))
         (header (funcall line labels))
         (separator (concat "|"
                            (mapconcat (lambda (_label) " --- |")
                                       labels "")))
         (body '()))
    (dolist (row rows)
      (push (funcall line (mapcar #'nixos--export-cell
                                  (append (cdr row) nil)))
            body))
    (concat (mapconcat #'identity
                       (cons header (cons separator (nreverse body)))
                       "\n")
            "\n")))

(defconst nixos--nix-identifier-re
  "\\`[a-zA-Z_][a-zA-Z0-9_'-]*\\'"
  "Regexp matching one bare Nix attribute name.")

(defun nixos--nix-attribute-segment (segment)
  "Return Nix attribute SEGMENT, quoted when it is no identifier.
The quoted form escapes the interpolation opener, so an attribute
name that carries one stays a literal name."
  (declare (pure t) (side-effect-free t))
  (if (string-match-p nixos--nix-identifier-re segment)
      (concat "." segment)
    (concat ".\""
            (replace-regexp-in-string "[\\\"]\\|\\${" "\\\\\\&" segment)
            "\"")))

(defun nixos--export-nix (rows)
  "Return ROWS as a Nix list of attributes below `pkgs'.
A segment that is no Nix identifier is quoted, so an attribute path
with a leading digit stays valid."
  (declare (pure t) (side-effect-free t))
  (concat "[\n"
          (mapconcat (lambda (row)
                       (concat "  pkgs"
                               (mapconcat #'nixos--nix-attribute-segment
                                          (split-string (car row) "\\.")
                                          "")))
                     rows "\n")
          "\n]\n"))

(defun nixos--export-buffer (label text)
  "Show the read-only export buffer that LABEL names with TEXT.
A repeat export of the same format and table reuses the buffer."
  (let ((buffer (get-buffer-create
                 (format "*Nix %s export: %s*"
                         (or nixos--browse-table-type 'table) label))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)
        (goto-char (point-min))
        (special-mode)
        (setq-local default-directory
                    (or (nixos--ensure-nixpkgs-root)
                        default-directory))
        (set-buffer-modified-p nil)))
    (pop-to-buffer buffer nixos-display-buffer-action)))

(defun nixos-browse-export-markdown ()
  "Export the visible table rows to a read-only Markdown buffer.
The export follows the current sort, the filter and the groups."
  (declare (modes nixos-browse-options-mode nixos-browse-packages-mode))
  (interactive)
  (unless (derived-mode-p 'list-mode)
    (user-error "Not a nixos table buffer"))
  (nixos--export-buffer "markdown"
                        (nixos--export-markdown
                         (nixos--browse-table-rows))))

(defun nixos-browse-export-nix ()
  "Export the visible package rows as a Nix list below `pkgs'.
The text pastes into `environment.systemPackages'."
  (declare (modes nixos-browse-options-mode nixos-browse-packages-mode))
  (interactive)
  (unless (derived-mode-p 'list-mode)
    (user-error "Not a nixos table buffer"))
  (unless (eq nixos--browse-table-type 'package)
    (user-error "Only a package table exports as a Nix list"))
  (nixos--export-buffer "nix"
                        (nixos--export-nix
                         (nixos--browse-table-rows))))

(defvar-keymap nixos-browse-table-export-map
  :doc "Export keymap for nixos table buffers."
  "m" #'nixos-browse-export-markdown
  "n" #'nixos-browse-export-nix)

(defun nixos--browse-table-context-command (position buffer function)
  "Return a command that moves point to POSITION in BUFFER and calls FUNCTION.
A context menu click leaves point alone, and the menu command can
run in another buffer, so the command restores both first."
  (lambda ()
    (interactive)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (integer-or-marker-p position)
          (goto-char (min position (point-max))))
        (funcall function)))))

(defun nixos-browse-table-context-menu (menu click)
  "Fill MENU with the table commands for the row under CLICK.
A click below the last row adds nothing, so the plain Emacs menu
stays.  A table mode adds this function to
`context-menu-functions' buffer-locally."
  (let* ((start (event-start click))
         (position (posn-point start))
         (buffer (current-buffer))
         (row (nixos--browse-table-row-at-event click)))
    (when (and row (derived-mode-p 'list-mode))
      (let ((command (lambda (function)
                       (nixos--browse-table-context-command position buffer
                                                           function))))
        (define-key-after menu [nixos-browse-table-open]
          (list 'menu-item "Open Details"
                (funcall command
                         (lambda ()
                           (nixos--browse-table-display
                            row nixos-display-buffer-action)))))
        (define-key-after menu [nixos-browse-table-open-other-window]
          (list 'menu-item "Open in Other Window"
                (funcall command
                         (lambda ()
                           (nixos--browse-table-display
                            row #'display-buffer-other-window)))))
        (define-key-after menu [nixos-browse-table-copy-name]
          (list 'menu-item "Copy Name"
                (funcall command #'nixos-browse-table-copy-name)))
        (define-key-after menu [nixos-browse-table-export-markdown]
          (list 'menu-item "Export as Markdown"
                #'nixos-browse-export-markdown))
        (define-key-after menu [nixos-browse-table-export-nix]
          (list 'menu-item "Export as Nix List"
                #'nixos-browse-export-nix
                :enable (eq nixos--browse-table-type 'package)))
        (define-key-after menu [nixos-browse-table-refresh-separator]
          menu-bar-separator)
        (define-key-after menu [nixos-browse-table-refresh]
          '(menu-item "Refresh" revert-buffer))))
    menu))


;;; Browse Table Mode (shared macro)

(cl-defmacro nixos--define-browse-mode (type &key mode-label buffer-name
                                             columns sort-key
                                             extract-fields
                                             visit-fn url-fmt cache-fn
                                             name-fn group-fn collection-fn)
  "Define a `list-mode' browse table for TYPE (a symbol, e.g. option).
TYPE names the mode, its keymap, its command and its helper
functions.  MODE-LABEL is the mode line indicator.  BUFFER-NAME is
the name of the table buffer.  COLUMNS is the value of
`list-mode-columns', and SORT-KEY the initial sort key.
EXTRACT-FIELDS holds one form per cell after the name over OBJECT,
and VISIT-FN is the command that opens a detail buffer.  URL-FMT is
the URL template of the search command.  CACHE-FN returns a hash
table of objects and NAME-FN returns the name of an object.
GROUP-FN, when non-nil, takes an entry name and returns the group
name of that entry.  COLLECTION-FN returns the `list-collection'
of the table.  Internal use only."
  (declare (indent 1))
  (let* ((typestr (symbol-name type))
         (mode (intern (format "nixos-browse-%ss-mode" typestr)))
         (mode-map (intern (format "nixos-browse-%ss-mode-map" typestr)))
         (visit (intern (format "nixos-browse-%ss-visit" typestr)))
         (search-url (intern (format "nixos-browse-%ss-search-url" typestr)))
         (cmd (intern (format "nixos-browse-%ss" typestr)))
         (open-fn (intern (format "nixos-browse-%ss--open" typestr)))
         (row-fn (intern (format "nixos-browse-%ss--row" typestr)))
         (rows-fn (intern (format "nixos-browse-%ss--rows" typestr)))
         (current-name-fn (intern (format "nixos-browse-%ss--current-name" typestr))))
    `(progn
       (defvar-keymap ,mode-map
         :doc ,(format "Keymap for `%s'." mode)
         :parent list-mode-map
         "RET" #',visit
         "o" #'nixos-browse-table-other-window
         "w" #'nixos-browse-table-copy-name
         "e" nixos-browse-table-export-map
         "<remap> <nix-mode>" #'nixos-browse-export-nix
         "<remap> <nix-ts-mode>" #'nixos-browse-export-nix
         "<remap> <markdown-ts-mode>" #'nixos-browse-export-markdown
         "<remap> <tabulated-list-sort>" #'list-mode-sort
         "<mouse-2>" #'nixos-browse-table-other-window-mouse
         ;; A row of these tables is a leaf, so a toggle only signals.
         "TAB" #'ignore
         "<double-mouse-1>" #'ignore
         ,@(if url-fmt
               `("b"   #',search-url)
             nil))

       (define-derived-mode ,mode list-mode
         ,mode-label
         ,(format "Major mode for browsing Nix %s in a sortable table.

\\{%s}" typestr mode-map)
         :interactive nil
         (setq-local list-mode-columns ,columns)
         (setq-local list-mode-default-sort-key ',sort-key)
         (setq-local tabulated-list-groups
                     ,(if group-fn
                          `(lambda ()
                             (when nixos-option-groups
                               (nixos--group-entries
                                tabulated-list-entries ,group-fn)))
                        nil))
         (list-mode-init)
         (hl-line-mode 1)
         (setq-local nixos--browse-table-rows-function #',rows-fn)
         (setq-local list-mode-refresh-function #'nixos--browse-table-refresh)
         (setq-local nixos--browse-table-type ',type)
         (setq-local bookmark-make-record-function
                     #'nixos--browse-table-bookmark-make-record)
         (when (boundp 'context-menu-functions)
           ;; The library's menu offers a row toggle that has nothing to
           ;; toggle here, and it repeats the visit and refresh items that
           ;; this menu carries.
           (remove-hook 'context-menu-functions
                        #'list-mode-context-menu t)
           (add-hook 'context-menu-functions
                     #'nixos-browse-table-context-menu nil t)))

       (defun ,row-fn (object)
         ,(format "Return a browse table row for %s OBJECT." typestr)
         (let ((name (funcall ,name-fn object)))
           (make-nixos-table-row
            :name name
            :cells (vector (nixos--propertize name 'nixos-package-name)
                           ,@extract-fields)
            :visit #',visit-fn)))

       (defun ,rows-fn (&optional name-list)
         ,(format "Return the rows of the %s table.
When NAME-LIST is non-nil, only include rows whose names appear in
the list." typestr)
         (let ((items (,cache-fn))
               rows)
           (if (= (hash-table-count items) 0)
               (user-error "No %s loaded (check the JSON file)" ,typestr)
             (maphash
              (lambda (_key object)
                (let ((name (funcall ,name-fn object)))
                  (when (or (null name-list) (member name name-list))
                    (push (,row-fn object) rows))))
              items)
             (nreverse rows))))

       (defun ,current-name-fn ()
         ,(format "Return the %s name at point, or signal an error." typestr)
         (or (list-mode-key-at-point)
             (user-error "No %s on this line" ,typestr)))

       (defun ,visit ()
         ,(format "Display details for the %s at point." typestr)
         (interactive)
         (,visit-fn (,current-name-fn)))

       ,(if url-fmt
            `(defun ,search-url ()
               ,(format "Open the current %s on search.nixos.org." typestr)
               (interactive)
               (browse-url (nixos--search-url ,url-fmt (,current-name-fn))))
          nil)

       (defun ,open-fn (context)
         ,(format "Display the Nix %s table for CONTEXT.
CONTEXT is a plist with :name-list and :name-prefix." typestr)
         (let ((name-list (plist-get context :name-list))
               (name-prefix (plist-get context :name-prefix)))
           (let ((buf-name (if name-prefix
                               (concat (substring ,buffer-name 0 -1)
                                       ": " name-prefix "*")
                             ,buffer-name)))
             (let ((buf (get-buffer-create buf-name)))
               (with-current-buffer buf
                 (,mode)
                 (setq-local nixos--browse-name-list name-list)
                 (setq-local nixos--browse-name-prefix name-prefix)
                 (setq-local default-directory
                             (or (nixos--ensure-nixpkgs-root)
                                 default-directory)))
               ;; The first print fits the columns of the selected window,
               ;; so the buffer takes that window before the rows print.
               (switch-to-buffer buf)
               (nixos--browse-table-refresh)))))

       ;;;###autoload
       (defun ,cmd (&optional name-list name-prefix)
         ,(format "Display Nix %s in a browsable table.
%s are shown with sortable columns.
\<%s>
\\[%s] on an entry to view full details,
\\[%s] to open on search.nixos.org,
\\[revert-buffer] to reload the data.
The `e' prefix exports the visible rows.

When NAME-LIST is non-nil (a list of names), only those entries
are displayed.  This is used by Embark export.

When NAME-PREFIX is non-nil, it is appended to the buffer name
(e.g. \"*NixOS Options: htop*\"), allowing multiple searches
to coexist in separate buffers.

Emacs' built-in narrowing (\\[narrow-to-defun] etc.) can be used
to filter the view in-place." typestr typestr mode-map visit search-url)
         (interactive)
         (list-collection-display-list
          (funcall ',collection-fn)
          (list :name-list name-list :name-prefix name-prefix))))))

(defun nixos--option-columns ()
  "Return the columns of the option table."
  (vector (list "Option" 50 t)
          (list "Type" 20 t)
          (list "Description" 0 nil)))

;; Options table

(nixos--define-browse-mode option
  :mode-label "NixOS-Options"
  :buffer-name "*NixOS Options*"
  :columns (nixos--option-columns)
  :sort-key ("Option" . nil)
  :group-fn #'nixos--option-group-name
  :extract-fields ((or (nixos-option-type object) "")
                   (nixos--propertize
                    (or (nixos--trim-description
                         (nixos-option-description object)) "")
                    'nixos-description))
  :visit-fn nixos-option
  :url-fmt nixos-option-search-url-template
  :cache-fn nixos--options-load
  :name-fn #'nixos-option-name
  :collection-fn nixos--option-collection)


;;; Eldoc

(defun nixos-eldoc-function (callback &rest _ignored)
  "Return eldoc documentation for the NixOS option at point.
Call CALLBACK with the option description when point is on a
NixOS option reference in `nix-mode'.  Only returns docs when the
options cache is already populated (does not trigger a load)."
  (when (and (derived-mode-p 'nix-mode)
             nixos--options-cache)
    (when-let* ((opt (nixos--option-at-point))
                (option (gethash opt nixos--options-cache)))
      (funcall callback (or (nixos-option-description option) "")))))

;;;###autoload
(defun nixos-eldoc-setup ()
  "Enable eldoc support for NixOS options in the current buffer.
Add this alongside `nixos-thing-at-point-setup' in
`nix-mode-hook' for full integration:

  (add-hook \\='nix-mode-hook #\\='nixos-thing-at-point-setup)
  (add-hook \\='nix-mode-hook #\\='nixos-eldoc-setup)"
  (add-hook 'eldoc-documentation-functions
            #'nixos-eldoc-function nil t))


;;; Package Browse Mode

(defun nixos--package-columns ()
  "Return the columns of the package table."
  (vector (list "Package" 40 t)
          (list "Version" 15 'nixos--package-version-lessp
                :right-align t)
          (list "Description" 0 nil)))

(nixos--define-browse-mode package
  :mode-label "NixOS-Packages"
  :buffer-name "*Nix Packages*"
  :columns (nixos--package-columns)
  :sort-key ("Package" . nil)
  :extract-fields ((nixos--propertize (or (nixos-package-version object) "")
                                      'nixos-version)
                   (nixos--propertize
                    (or (nixos--trim-description
                         (nixos--package-summary object)) "")
                    'nixos-description))
  :visit-fn nixos-package
  :url-fmt nixos-package-search-url-template
  :cache-fn nixos--packages-load
  :name-fn #'nixos-package-name
  :collection-fn nixos--package-collection)


;; The browse-table commands are defined inside the macro above; the
;; ;;;###autoload cookie sits indented in the macro body so the
;; loaddefs scraper never sees it.  Emit explicit autoloads so the
;; commands are available before the package loads.
(autoload 'nixos-browse-options "nixos" nil t)
(autoload 'nixos-browse-packages "nixos" nil t)


;;; Embark

;; Value-less defvars: silence the byte-compiler without binding the
;; variables, so embark's own `defcustom' defaults survive when
;; nixos.el loads first.
(defvar embark-exporters-alist)
(defvar embark-keymap-alist)
(defvar embark-general-map)
(defvar embark-target-finders)

(defun nixos--embark-export-option (candidates)
  "Export the NixOS option CANDIDATES to a browse table."
  (nixos-browse-options candidates))

(defun nixos--embark-export-package (candidates)
  "Export the Nix package CANDIDATES to a browse table."
  (nixos-browse-packages candidates))

(defun nixos--embark-browse-option-url (cand)
  "Open CAND on search.nixos.org options."
  (browse-url (nixos--search-url nixos-option-search-url-template cand)))

(defun nixos--embark-browse-package-url (cand)
  "Open CAND on search.nixos.org packages."
  (browse-url (nixos--search-url nixos-package-search-url-template cand)))

(defvar-keymap nixos-embark-option-map
  :doc "Embark actions for NixOS option candidates.
The parent is set to `embark-general-map' once Embark loads."
  "RET" #'nixos-option
  "b"   #'nixos--embark-browse-option-url
  "i"   #'insert)

(defvar-keymap nixos-embark-package-map
  :doc "Embark actions for Nix package candidates.
The parent is set to `embark-general-map' once Embark loads."
  "RET" #'nixos-package
  "b"   #'nixos--embark-browse-package-url
  "i"   #'insert)

(defun nixos--property-bounds (property)
  "Return the bounds of PROPERTY around point, or nil.
The bounds cover the display text that carries PROPERTY, the way
Embark finds the extent of a `shr-url'."
  (when (get-text-property (point) property)
    (cons (previous-single-property-change
           (min (1+ (point)) (point-max)) property nil (point-min))
          (next-single-property-change (point) property nil (point-max)))))

(defun nixos--embark-target-value (thing kind)
  "Return an Embark target of THING with KIND from the value at point.
THING is a key of `list-value-things', such as `url' or `filename',
and KIND is the Embark target type, such as `url' or `file'."
  (when-let* ((value (list-value-at-point))
              (target (cdr (assq thing (list-value-things value))))
              (bounds (nixos--property-bounds 'list-value)))
    (cons kind (cons target bounds))))

(defun nixos--embark-target-url-at-point ()
  "Target the real URL of the typed value at point.
`embark-target-url-at-point' reads the URL through `thing-at-point'
and its bounds through `list-value--bounds-at-point`.  This finder
uses the value at point for both, and returns nil outside a typed
URL value."
  (nixos--embark-target-value 'url 'url))

(defun nixos--embark-target-file-at-point ()
  "Target the real path of the typed value at point.
`embark-target-file-at-point' asks `ffap-file-at-point' about the
buffer text, so a shortened path answers nothing.  This finder uses
the value at point for both, and returns nil outside a typed path
value."
  (nixos--embark-target-value 'filename 'file))

(with-eval-after-load 'embark
  ;; `defvar-keymap :parent' is evaluated once, at definition time,
  ;; when `embark-general-map' may not exist yet — wire it up here.
  (set-keymap-parent nixos-embark-option-map embark-general-map)
  (set-keymap-parent nixos-embark-package-map embark-general-map)
  (add-to-list 'embark-exporters-alist
               '(nixos-option . nixos--embark-export-option))
  (add-to-list 'embark-exporters-alist
               '(nixos-package . nixos--embark-export-package))
  (add-to-list 'embark-keymap-alist
               '(nixos-option . nixos-embark-option-map))
  (add-to-list 'embark-keymap-alist
               '(nixos-package . nixos-embark-package-map))
  ;; A shortened path defeats `ffap-file-at-point' and a shortened URL
  ;; label defeats the URL regexp, so finders of our own read the
  ;; `list-value' property.  They return nil elsewhere, and they run
  ;; before the builtin finders because `add-hook' prepends by default.
  (add-hook 'embark-target-finders #'nixos--embark-target-file-at-point)
  (add-hook 'embark-target-finders #'nixos--embark-target-url-at-point))

(provide 'nixos)
;;; nixos.el ends here
