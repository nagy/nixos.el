;;; nixos-iets-test.el --- Tests for nixos-iets  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Daniel Nagy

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

;; To run these tests:
;;
;;   (require 'nixos-iets-test)
;;   (require 'ert)
;;
;; Then: M-x ert RET nixos-iets

;;; Code:

(require 'nixos-iets)
(require 'ert)
(require 'cl-lib)

(ert-deftest nixos-iets-executable-is-customizable ()
  "The iets executable is a defcustom."
  (should (custom-variable-p 'nixos-iets-executable))
  (should (stringp nixos-iets-executable)))

(ert-deftest nixos-iets-nix-string ()
  "Escape Nix string special characters."
  (should (equal (nixos-iets--nix-string "a\"b\\c\n${x}")
                 (concat "\"" "a" "\\\"" "b" "\\\\"
                         "c" "\\n" "\\${x}" "\""))))

(ert-deftest nixos-iets-arg-value ()
  "Convert alist values to Nix expressions for `--arg'."
  (let ((nix-store-dir "/nix/store"))
    (should (equal (nixos-iets--arg-value "/nix/store/aaa-src")
                   "builtins.storePath \"/nix/store/aaa-src\""))
    (should (equal (nixos-iets--arg-value "a\"b")
                   "\"a\\\"b\""))
    (should (equal (nixos-iets--arg-value 42) "42"))))

(ert-deftest nixos-iets-store-path ()
  "The build output parser returns the first store path."
  (let ((nix-store-dir "/nix/store"))
    (should (equal (nixos-iets--store-path
                    '("warning" "/nix/store/aaa-out"
                      "/nix/store/bbb-dev"))
                   "/nix/store/aaa-out"))
    (should-error (nixos-iets--store-path '("no path"))
                  :type 'user-error)))

(ert-deftest nixos-iets-build ()
  "Build an attribute with iets and return its output store path."
  (let ((nixos-iets-executable "iets")
        (nix-store-dir "/nix/store"))
    (cl-letf (((symbol-function 'nixos-iets--run-process)
               (lambda (program args)
                 (should (equal program "iets"))
                 (should (equal args
                                '("build" "--impure"
                                  "/example/nur-packages"
                                  "-A" "lib.unpackFileRipunzip"
                                  "--arg" "src"
                                  "builtins.storePath \"/nix/store/aaa-src\""
                                  "--arg" "name" "\"a\\\"b\"")))
                 "/nix/store/aaa-out\n")))
      (should (equal (nixos-iets-build
                      "/example/nur-packages"
                      "lib.unpackFileRipunzip"
                      '(("src" . "/nix/store/aaa-src")
                        ("name" . "a\"b")))
                     "/nix/store/aaa-out")))))

(provide 'nixos-iets-test)
;;; nixos-iets-test.el ends here
