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

;; Opt-in helpers for building Nix attributes with iets.
;; Load the module with:
;;
;;   (require 'nixos-iets)
;;
;; iets has no store of its own, so callers still use the real
;; `nix store add' to put a source file in the store before building.

;;; Code:

(require 'nixos)
(require 'nix)
(require 'seq)
(require 'subr-x)

;; NIX-EMACS-PROGRAM: nixos-iets-executable iets
(defcustom nixos-iets-executable "iets"
  "Path to the iets executable.
The Nix build pins this to the store path of `pkgs.iets'.  Elsewhere,
install iets and leave the default."
  :type 'string
  :group 'nixos)

(defun nixos-iets--run-process (program args)
  "Run PROGRAM with ARGS and return its standard output.
Signal a `user-error' with the error output when the exit status
is non-zero or PROGRAM is missing."
  (let ((stderr-file (make-temp-file "nixos-stderr-")))
    (unwind-protect
        (with-temp-buffer
          (condition-case err
              (let ((status (apply #'call-process
                                   program nil (list t stderr-file) nil
                                   args)))
                (if (zerop status)
                    (buffer-string)
                  (user-error "%s failed: %s"
                              program
                              (with-temp-buffer
                                (insert-file-contents stderr-file)
                                (string-trim (buffer-string))))))
            (file-missing
             (user-error "%s executable not found: %s"
                         program (error-message-string err)))))
      (delete-file stderr-file))))

(defun nixos-iets--store-path (lines)
  "Return the first store path in build output LINES.
Signal a `user-error' when LINES holds no store path."
  (let* ((prefix (concat nix-store-dir "/"))
         (outputs (seq-filter (lambda (line)
                                (string-prefix-p prefix line))
                              lines)))
    (or (car outputs)
        (user-error "No store path in the build output: %s" lines))))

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

(defun nixos-iets--arg-value (value)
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

(defun nixos-iets-build (nix-file attribute &optional args)
  "Build NIX-FILE with iets and return the first output store path.
ATTRIBUTE is an attribute path or nil.  ARGS is an alist of
\(NAME . VALUE) pairs passed as `--arg NAME VALUE'.  String values
under `nix-store-dir' become `builtins.storePath' expressions and
other strings become Nix string literals."
  (let ((arguments
         (append
          (list "build" "--impure" nix-file)
          (when attribute (list "-A" attribute))
          (mapcan (lambda (arg)
                    (list "--arg" (format "%s" (car arg))
                          (nixos-iets--arg-value (cdr arg))))
                  args))))
    (nixos-iets--store-path
     (split-string
      (nixos-iets--run-process nixos-iets-executable arguments)
      "\n" t))))

(provide 'nixos-iets)
;;; nixos-iets.el ends here
