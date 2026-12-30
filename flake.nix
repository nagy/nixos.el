{
  description = "Browse NixOS options and packages from Emacs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      # One nixpkgs closure, no duplicates.
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # The house Emacs package build, ERT run, lint gate and formatter.
    common.url = "github:nagy/common";
    # The table mode that the browse tables derive from.  It is not in
    # nixpkgs, so the package comes from its own flake; nixpkgs and the
    # house part follow ours, so both packages are built by one Emacs.
    emacs-list-mode = {
      url = "github:nagy/emacs-list-mode";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.common.follows = "common";
      inputs.flake-parts.follows = "flake-parts";
      inputs.treefmt-nix.follows = "treefmt-nix";
    };
  };

  outputs =
    inputs@{
      flake-parts,
      nixpkgs,
      treefmt-nix,
      common,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        # The first brings the `treefmt` option, the `formatter` that
        # `nix fmt` runs and the `checks.treefmt` gate; the second the
        # formatter settings; the third `nagy.emacs`, which supplies
        # `melpaBuild`, the ERT run, the lint gate and the dev shell.
        treefmt-nix.flakeModule
        common.flakeModules.treefmt
        common.flakeModules.emacs
      ];

      systems = [ "x86_64-linux" ];

      perSystem =
        {
          system,
          pkgs,
          ...
        }:
        let
          # Options JSON from a minimal NixOS evaluation (empty config).
          # The derivation hits the NixOS binary cache, so no local build
          # is needed on a hit.  Evaluated against this flake's nixpkgs
          # input (pkgs.path) instead of <nixpkgs>, since flakes have no
          # NIX_PATH lookup.
          nixosOptionsJson =
            let
              emptyEval = import "${pkgs.path}/nixos/lib/eval-config.nix" {
                inherit system;
                modules = [ { system.stateVersion = "25.05"; } ];
              };
            in
            "${emptyEval.config.system.build.manual.optionsJSON}/share/doc/nixos/options.json";

          # Offline package-search index built from the same nixpkgs, so
          # the baked-in store paths always agree with the evaluated
          # package metadata.
          nixosSearchJson =
            pkgs.runCommandLocal "nix-search.json"
              {
                nativeBuildInputs = [
                  pkgs.nixVersions.latest
                  pkgs.writableTmpDirAsHomeHook
                  pkgs.jq
                ];
                meta.description = "Offline package-search index for nixos.el";
              }
              ''
                echo '{"flakes":[],"version":2}' > empty-registry.json
                nix --offline --store ./. \
                  --extra-experimental-features 'nix-command flakes' \
                  --option flake-registry $PWD/empty-registry.json \
                  search path:${pkgs.path} --json "" | jq --sort-keys > $out
              '';
        in
        {
          # Version, description, licence, homepage and maintainers come
          # from the header of nixos.el.  What the header cannot say about
          # this flake goes below.
          nagy.emacs = {
            enable = true;
            src = ./.;
            name = "nixos";

            # The one metadata field with no header of its own.
            meta.longDescription = ''
              Completing-read and list-mode table interfaces for browsing
              NixOS options, Nix packages and flake outputs.

              The option and package indexes are baked in as Nix store
              paths, so the package needs no runtime configuration when it
              comes from this flake.
            '';

            # The `Package-Requires' header says list-mode,
            # magit-section and nix-mode; these are the same three as
            # derivations.
            packageRequires = [
              inputs.emacs-list-mode.packages.${system}.default
              pkgs.emacsPackages.magit-section
              pkgs.emacsPackages.nix-mode
            ];

            # Evil backs the opt-in evil-nixos.el layer and its test suite,
            # and Magit backs the commit section of a flake overview.  The
            # package byte-compiles and tests against both but requires
            # neither, so neither reaches the user's environment.
            #
            # list-mode, magit-section and nix-mode repeat here even
            # though they are declared: the dev shell's wrapper descends
            # into the `elpa' directory of a `buildRequires' package only,
            # so a declared dependency alone is unloadable in `nix develop'.
            buildRequires = [
              pkgs.emacsPackages.evil
              pkgs.emacsPackages.magit
              inputs.emacs-list-mode.packages.${system}.default
              pkgs.emacsPackages.magit-section
              pkgs.emacsPackages.nix-mode
            ];

            # The opt-in layer is named after its own prefix, so
            # package-lint has to be told that `evil-nixos-' belongs to
            # nixos.el and to its test file.
            lint.prefixes = [ "evil-nixos" ];

            lint.extraEval = [
              # Warnings print but do not fail.  The three this package
              # provokes are deliberate: nix-mode ships MELPA date versions,
              # so no version pin is both real and non-snapshot; the private
              # bookmark handler needs `;;;###autoload' to answer in a fresh
              # Emacs; and the Embark glue has no load-time hook other than
              # `with-eval-after-load'.  Errors still fail the gate, which is
              # where a missing header or an unprefixed definition lands.
              ''
                (setq package-lint-batch-fail-on-warnings nil)
              ''
            ];

            # Bake the store paths of the options/search JSON into the
            # defcustom defaults, so no runtime configuration is needed.
            postPatch = ''
              substituteInPlace nixos.el \
                --replace-fail '/etc/nixos-options.json' ${nixosOptionsJson}
              substituteInPlace nixos.el \
                --replace-fail '/etc/nixos-search.json' ${nixosSearchJson}
            '';

            # The package shells out to `nix' and `nix-instantiate'; a
            # `nix develop' shell starts without them.
            devShell.extraPackages = [ pkgs.nix ];
          };
        };
    };
}
