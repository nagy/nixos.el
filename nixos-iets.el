;;; nixos-iets.el --- Run iets commands for nixos  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Daniel Nagy

;; Author: Daniel Nagy
;; Keywords: tools, unix

;; This file is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.

;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU Affero General Public License for more details.

;; You should have received a copy of the GNU Affero General Public License
;; along with this file.  If not, see
;; <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Opt-in helpers for evaluating and building Nix derivations with iets.
;; Load the module with:
;;
;;   (require 'nixos-iets)
;;
;; iets has no store of its own, so callers still use the real
;; `nix store add' to put a source file in the store before
;; instantiating.

;;; Code:

(require 'nixos)
(require 'nix)
(require 'subr-x)

;; NIX-EMACS-PROGRAM: nixos-iets-executable iets
(defcustom nixos-iets-executable "iets"
  "Path to the iets executable.
The Nix build pins this to the store path of `pkgs.iets'.  Elsewhere,
install iets and leave the default."
  :type 'string
  :group 'nixos)

(defun nixos-iets--nix-string (string)
  "Return STRING as a Nix double-quoted string literal."
  (let ((result string))
    (setq result (replace-regexp-in-string "\\\\" (lambda (_) "\\\\") result t t))
    (setq result (replace-regexp-in-string "\"" (lambda (_) "\\\"") result t t))
    (setq result (replace-regexp-in-string "\n" (lambda (_) "\\n") result t t))
    (setq result (replace-regexp-in-string "\r" (lambda (_) "\\r") result t t))
    (setq result (replace-regexp-in-string "\t" (lambda (_) "\\t") result t t))
    (setq result (replace-regexp-in-string "[$][{]" (lambda (_) "\\${") result t t))
    (concat "\"" result "\"")))

(defun nixos-iets--instantiate-value (value)
  "Return VALUE as a Nix expression for `--arg'.
A string under `nix-store-dir' becomes a `builtins.storePath'
expression, another string becomes a Nix string literal and any
other value is formatted as a Nix expression."
  (cond
   ((and (stringp value)
         (string-prefix-p (concat nix-store-dir "/") value))
    (format "builtins.storePath %s" (nixos-iets--nix-string value)))
   ((stringp value) (nixos-iets--nix-string value))
   (t (format "%s" value))))

(defun nixos-iets--derivation-path (output)
  "Return the first derivation path in OUTPUT.
Strip a classic output suffix such as `!dev' and ignore later lines."
  (let* ((trimmed (string-trim output))
         (line (car (split-string trimmed "\n" t))))
    (if (or (null line) (string-empty-p line))
        (user-error "The iets nix-instantiate command produced no output")
      (car (split-string line "!")))))

(defun nixos-iets-instantiate (nix-file attribute &optional args)
  "Instantiate NIX-FILE with iets and return the derivation path.
ATTRIBUTE is an attribute path or nil.  ARGS is an alist of
\(NAME . VALUE) pairs passed as `--arg NAME VALUE'.  String values
under `nix-store-dir' become `builtins.storePath' expressions and
other strings become Nix string literals."
  (let ((arguments
         (append
          (list "nix-instantiate" nix-file)
          (when attribute (list "-A" attribute))
          (mapcan (lambda (arg)
                    (list "--arg" (format "%s" (car arg))
                          (nixos-iets--instantiate-value (cdr arg))))
                  args))))
    (nixos-iets--derivation-path
     (nixos--run-process nixos-iets-executable arguments))))

(defun nixos-iets-build-derivation (drv)
  "Build DRV with iets and return the first output store path."
  (nixos--build-store-path
   (split-string
    (nixos--run-process nixos-iets-executable (list "build" drv))
    "\n" t)))

(provide 'nixos-iets)
;;; nixos-iets.el ends here
