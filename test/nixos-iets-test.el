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

(ert-deftest nixos-iets-instantiate ()
  "Build the iets nix-instantiate argument list and read its output."
  (let ((nixos-iets-executable "iets")
        (nix-store-dir "/nix/store"))
    (cl-letf (((symbol-function 'nixos--run-process)
               (lambda (program args)
                 (should (equal program "iets"))
                 (should (equal args
                                '("nix-instantiate" "<nixpkgs>"
                                  "-A" "hello"
                                  "--arg" "src"
                                  "builtins.storePath \"/nix/store/aaa-src\""
                                  "--arg" "name" "\"a\\\"b\"")))
                 "/nix/store/aaa-drv.drv!dev\n")))
      (should (equal (nixos-iets-instantiate
                      "<nixpkgs>" "hello"
                      '(("src" . "/nix/store/aaa-src")
                        ("name" . "a\"b")))
                     "/nix/store/aaa-drv.drv")))))

(ert-deftest nixos-iets-derivation-path ()
  "Normalize the output of classic nix-instantiate."
  (should (equal (nixos-iets--derivation-path
                  "/nix/store/aaa-drv.drv\n")
                 "/nix/store/aaa-drv.drv"))
  (should (equal (nixos-iets--derivation-path
                  "/nix/store/aaa-drv.drv!dev\n/nix/store/bbb.drv\n")
                 "/nix/store/aaa-drv.drv"))
  (should-error (nixos-iets--derivation-path "  \n")
                :type 'user-error))

(ert-deftest nixos-iets-build-derivation ()
  "Run iets build and return the first output store path."
  (let ((nixos-iets-executable "iets")
        (nix-store-dir "/nix/store"))
    (cl-letf (((symbol-function 'nixos--run-process)
               (lambda (program args)
                 (should (equal program "iets"))
                 (should (equal args
                                '("build" "/nix/store/x.drv")))
                 "warning\n/nix/store/aaa-out\n")))
      (should (equal (nixos-iets-build-derivation "/nix/store/x.drv")
                     "/nix/store/aaa-out")))))

(provide 'nixos-iets-test)
;;; nixos-iets-test.el ends here
