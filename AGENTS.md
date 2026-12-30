# AGENTS.md — nixos.el

## Purpose

`nixos.el` is an Emacs package that browses NixOS options, Nix packages and
Nix flake outputs.  It serves `completing-read` and `list-mode` table
front ends, and it renders details through `list-mode`'s detail layer.
Two opt-in layers add Org links and Evil bindings.  Emacs 31.1 is the
floor.  The license is AGPL3+, and the package is named `nixos`.

The user-facing feature list, the key tables and the short-display behavior
live in `README.org`.

## Layout

- `nixos.el`: caches, Nix callers, browse mode, detail buffers, flake
  browser, collection declarations, browse tables, Embark glue.
- `nixos-iets.el`: iets command helpers.  Opt-in, the user loads it.
- `ol-nixos.el`: Org link types.  Opt-in, the user loads it.
- `evil-nixos.el`: Evil bindings.  Opt-in, the user loads it.
- `test/`: ERT suites, one file per source unit.
- `flake.nix`: the `nagy.emacs` config of `github:nagy/common`, which
  supplies `melpaBuild`, the ERT run, the lint gate, the dev shell and the
  formatter, plus the two baked JSON files.  Version, description, licence,
  homepage and maintainers come from the header of `nixos.el`;
  `meta.longDescription` is the only metadata the flake states itself.
- `emacs-screenshot.nix`: reproducible screenshot of a browse buffer.

## Build and test

- Run `nix build` before you commit.
- Run `nix flake check`.  That builds the package (whose `checkPhase` runs
  the ERT suites), the lint gate (`package-lint` plus checkdoc) and the
  treefmt gate.
- Run `nix fmt` after an edit.  It runs treefmt through the flake.  Do not
  run `nixfmt` alone.
- Run one suite in the shell with `emacs --batch -L . -L test --eval
  '(package-initialize)' -l test/nixos-test.el -f
  ert-run-tests-batch-and-exit`.  `package-initialize` puts the
  dependencies, `nix-mode` included, on the load path.  The Evil suite
  needs the `nix develop` shell, because a bare Emacs has no Evil.
- `nix develop` gives Emacs with `magit-section`, `nix-mode`, Evil and
  Magit loadable, plus the `nix` CLI and treefmt.

## Architecture

A command fills a cache of domain objects, a display function stores the
origin fields in `nixos--browse-` locals, installs a `nixos-detail-row`
with the object, and renders its `list-row-details` map through
`list-detail-render`.

### Data model

`nixos-option`, `nixos-package`, `nixos-flake-node` and
`nixos-flake-overview` are the central objects.  Constructors such as
`nixos-option-from-json`, `nixos-package-from-info` and
`nixos-package-from-search` normalize the raw JSON or alist once at the
boundary.  Caches hold these objects; display, tables, annotations,
eldoc and bookmarks read their slots.  `nixos-input` is one build input
of a package, and `nixos-commit` is the flake revision value with its
local repository and forge URL.  Do not reintroduce parallel raw shapes
in a renderer.

### Detail buffers

`nixos-browse-mode` derives from `list-detail-mode`.  A `nixos-detail-row`
carries one `object`; its `list-row-details` method calls the
`nixos-detail-map` generic.  The builders (`nixos--option-details`,
`nixos--package-details`, `nixos--flake-details` and
`nixos--flake-overview-details`) hold the fields.  There are no
section-hook defcustoms: a section is a container map value, a field is
a scalar, and a nil item value prints its key alone.

Use the list-mode typed values: `url` for URLs and forge references,
`list-path` for store paths, source positions and flake source paths,
`list-link` for clickable names, `list-time` for timestamps,
`nixos-commit` for flake revisions, and `list-cell` for face runs inside
a cell.  A detail map key is a string key path; keep it stable across a
refresh and unique among its siblings.  A `nixos-commit` with a local
directory asks `list-value-section` for a `commit` section when Magit is
available, and otherwise stays a plain leaf.

### Point keeping and folds

`list-detail-render` restores point to the section ident and line of the
previous render, and `magit-section`'s visibility cache keys a fold by
the key path, so a refresh keeps both.  A display function reuses the
buffer through `nixos--ensure-browse-mode`; calling `nixos-browse-mode`
again clears the fold state of `list-detail-mode`.  A line that a reader
must keep needs its own map entry; a platform item that names an output
or an input has its own key path.

### Collections

`nixos-option` and `nixos-browse-options` share one `list-collection`
from `list-mode-collection`, and `nixos-package` and
`nixos-browse-packages` share another.  The collection holds the cached
names as rows, their labels and annotations, raw input resolution, the
display visit and the table opener.  The display commands read one row
through `list-collection-display`; the generated browse commands open
the table through `list-collection-display-list` with the context of
`name-list` and `name-prefix`.  The concurrency rule of `list-mode`
stays: completion rows are synchronous from the cache, while the table
opener reloads the rows into the list buffer.

### Browse tables

The two search tables derive from `list-mode`.  One `nixos-table-row`
holds the name, which is also the row key and the first cell, the
printed cells and the visit command, and answers `list-row-cells`,
`list-row-visit`, `list-row-help-echo` and `list-row-mouse-face`.  The
library owns the print, the point keeping, the sort, the column fit and
the refit on a resize, so a table declares its columns and its rows and
nothing else.

`nixos--browse-table-rows-function` builds the rows from the
buffer-local filter, and `nixos--browse-table-refresh` installs them
through `list-mode-set-rows`.  Option groups go through
`tabulated-list-groups`, which the library's print honours.

The columns come from `nixos--option-columns` and
`nixos--package-columns` and not from a literal vector.

Do not replace `tabulated-list-printer` or the revert function of a
table: the printer attaches the row to every printed line, and
`list-mode-set-rows` skips a print that found equal rows.

### Render skip

`nixos--unless-rendered` compares a key with `nixos--browse-rendered`.  A
refresh that fetched equal data keeps the buffer text, the point, the folds
and the overlays.  Wrap the whole render in the macro.  Do not wrap one
field, and do not pass a key that leaves the data out.

### Package origin

`nixos--browse-source` holds nil, `(local . DIR)` or `(url . URL)`.  Refresh,
bookmarks and the `default-directory` rule all dispatch on it.  Extend that
enum for a new origin.  Do not add a parallel boolean.

A flake does not use it.  A flake buffer carries `nixos--browse-flake-ref`.

### Display text

Reference values carry the real URL or path under the `list-value` text
property through `list-mode-value`: `url` values use
`buffer-url-pretty-print` and `list-path` values use
`tired-shorten-path`, each guarded in the library.  Every command,
bookmark, key link action and `nixos--browse-` local reads the real
value.  Never read a path or a URL from the buffer text.  A URL inside a
description belongs to `goto-address-mode`, which marks it with an
overlay.

### Optional integrations

`embark`, `org`, `evil` and `magit` stay out of `Package-Requires`, and
`tired` and `buffer-url` stay optional to `list-mode-value`.  Guard a call
with `fboundp`, guard a hook with `with-eval-after-load`, and guard a test
with `skip-unless`.  Magit is loadable in the dev shell and the check for
its commit section, but a user installs it separately.

## Rules

- Keep the literal `/etc/nixos-options.json` and `/etc/nixos-search.json` in
  the two defcustoms.  The `postPatch` option in `flake.nix` replaces them.
  Keep `;; NIX-EMACS-PROGRAM: nixos-iets-executable iets` next to
  `nixos-iets-executable`; the house Emacs build pins its default.
- Keep the package header accurate: `nagy.emacs` reads `Version:`, the
  `;;; <file> --- <summary>` line, `SPDX-License-Identifier:`, `URL:` and
  `Maintainer:` from it, and stops evaluation when a field it needs is
  missing.  Nothing reads `Package-Requires:`, so keep that list and
  `packageRequires` in `flake.nix` in step by hand.
- Keep `nixos.el` free of a load of `ol-nixos.el` or `evil-nixos.el`.  The
  user loads both.  A load from inside `nixos.el` runs before its `provide`
  and raises a recursive load error.
- Keep `evil-nixos.el` byte-compiling without Evil.  Keep `nixos.el`
  byte-compiling without Embark.  `checkPhase` turns every warning into an
  error.
- Declare an external variable that a soft dependency owns with a
  value-less `(defvar var)`.  A value would replace the `defcustom` of the
  package that owns the variable when `nixos.el` loads first.
- Paint table text through `nixos--propertize`, and detail faces through
  `list-cell` or a typed value.  `list-detail` keeps both `face` and
  `font-lock-face` on every line.
- Detail values use the `list-mode` typed values: `url`, `list-path`,
  `list-link`, `list-time`, `nixos-commit` and `list-cell`.  Do not restore
  the old `nixos-url`, `nixos-path` or custom point-record machinery.
- Keep `nixos--package-output-re` on both `legacyPackages` and `packages`.
  A narrower regexp leaks the other prefix into an entry name and into the
  Nix export.
- A detail map label carries no colon; `list-detail` adds it.  A section
  heading carries no colon either.
## Conventions

- Follow checkdoc: an imperative summary under 80 columns, the body on the
  next line, and an empty line only before a later paragraph or a
  `\\{...}` listing.  Quote a symbol as `` `symbol' ``.
- Add `(declare (pure t) (side-effect-free t))` only when the result depends
  on the arguments alone.  A helper that reads a cache or a defcustom takes
  neither declaration.
- Keep side effects in interactive commands.
- Read a hash table from `json-parse-buffer` with `gethash`.  `let-alist`
  reads alists only.
- Read the `nixos--define-browse-mode` macro and the `nixos--browse-table-`
  defvars before you change a table.  A table that needs a behavior the
  library lacks gets it from the library, not from a printer or a fit of
  its own.
- A display command and its browse table command share one
  `list-collection` from `list-mode-collection`; it owns the cached rows,
  labels, annotations, raw input resolution, visit and table opener.  Do
  not hand-write a completion table or table opener beside it.

## Testing

- `test/nixos-test.el` covers `nixos.el` and `ol-nixos.el`.
  `test/nixos-iets-test.el` covers `nixos-iets.el`.
  `test/evil-nixos-test.el` covers `evil-nixos.el`.
- `checkPhase` loads `test/*-test.el` by glob, so a new file needs no flake
  edit.  It calls `package-initialize` first, so a test never skips for a
  dependency the build has.  A behavior change ships a test.
- A detail section test reads the tree through `magit-current-section`,
  `(oref section value)` as the key path or typed section value,
  `(oref section hidden)` and `(oref section content)`.  It does not read
  the buffer text.  A fold hides its body, so `search-forward` skips it.
- A table test builds its buffer with the mode, calls
  `nixos--browse-table-refresh` once and reads the rows through
  `list-row-key` and `list-row-cells`.  It never calls `tabulated-list-print`
  itself: the second print finds no queued row and drops the row
  properties, so every command at point answers nil.
- Mock `nixos--package-meta`, `nixos--call-nix-package-expr`,
  `nixos--call-nix-url-expr` and `nixos--call-nix-json`.  Do not mock
  `call-process`.
- After an edit, compare `(length (ert-select-tests t t))` with the number
  of `ert-deftest` forms.  A missing parenthesis nests the later tests and
  the suite still passes.  `check-parens` catches it.

## Dependencies

| Dependency | Required | Why |
|---|---|---|
| Emacs 31.1 | yes | the Emacs the build, lint gate and ERT phase run on. `json-parse-buffer`, `defvar-keymap` and `with-memoization` are the newest APIs the code uses. |
| magit-section | yes | `list-detail-mode` and the detail folds are its section trees |
| list-mode | yes | the browse tables and the detail buffers derive from it; it owns the row print, the detail map render, the typed values, the sort, the point keeping and the column fit |
| nix-mode | yes | `nix-instantiate-executable` and `nix-executable`; `nixos.el` loads it |
| nix CLI | optional | `nix flake show`, `nix flake metadata` and the `nix eval` of `nixos-flake-package-paths` |
| iets | optional | `nixos-iets.el` runs it; the `NIX-EMACS-PROGRAM` annotation pins its store path into `nixos-iets-executable` |
| org-mode | optional | `ol-nixos.el` |
| evil | optional | `evil-nixos.el` |
| magit | optional | `magit-show-commit` for a locally resolvable flake revision; without it the revision opens its forge commit URL |
| tired | optional | `tired-shorten-path` for `list-path` values in detail buffers |
| buffer-url | optional | `buffer-url-pretty-print` for `url` values in detail buffers |
| embark | optional | export targets and actions |
