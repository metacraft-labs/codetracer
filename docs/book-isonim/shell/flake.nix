{
  description =
    "The CodeTracer book's own shell: what building, testing and publishing docs.codetracer.com needs, and nothing else";

  # Kept apart from the repository's flake on purpose. The publishing job used
  # to enter the full development shell, which fetches some fifty flake inputs
  # before the first page is built, and ran out of time doing so. This flake
  # sits in a directory of its own, so `nix develop path:docs/book-isonim/shell`
  # copies two files, not the book and not the repository.
  inputs = {
    # The revision the repository's flake.lock resolves `nixpkgs` to.
    nixpkgs.url =
      "github:NixOS/nixpkgs/687f05a9184cad4eaf905c48b63649e3a86f5433";

    # Not used by the shell, so entering it does not fetch this. It is the
    # pin of the framework the book is built with; the book's other siblings
    # are pinned by repro.lock and by the design-system submodule.
    # ci/lib/book-isonim-siblings.sh reads all of them. To move this one:
    #   nix flake update isonim-docs --flake path:docs/book-isonim/shell
    isonim-docs = {
      url = "github:metacraft-labs/isonim-docs/agents";
      flake = false;
    };
  };

  outputs = { nixpkgs, ... }:
    let systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
    in {
      devShells = nixpkgs.lib.genAttrs systems (system:
        let pkgs = nixpkgs.legacyPackages.${system};
        in {
          default = pkgs.mkShell {
            packages = [
              pkgs.nim
              pkgs.just
              pkgs.mdbook # the old book, published under /old
              pkgs.python3 # scripts/check_published_pages.py
              pkgs.git
              pkgs.jq
              pkgs.curl
            ];
            # Read by `just test-book-isonim`.
            CT_BOOK_SHELL = "1";
          };
        });
    };
}
