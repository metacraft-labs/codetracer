## repro.nim — the siblings codetracer's tests run against.
##
## This is a project of its own, nested in codetracer, with its own
## `repro.lock`. It pins the scenario runner and its backends
## (DemoVideoScript, DemoVideoScript-TermAssert, DemoVideoScript-GuiAssert,
## DemoVideoScript-Playwright) and what they bring: TermAssert,
## TermAssertClient, nim-libvterm, nim-pty and GuiAssert; and the editor
## plugins the nvim and emacs flavours load (codetracer.nvim, codetracer.el).
##
## They are kept out of codetracer's own `repro.lock` on purpose. That lock is
## refreshed on every push from `repro.nim`, which names only what the product
## is built from, so the refresh drops any sibling a build does not use. Each
## time it did, every scenario job stopped before its first scenario. This lock
## is refreshed by hand, here, when a test pin moves.
##
## Consumers:
##   * `.github/actions/provision-repro-lock-siblings` (`test-siblings`) runs
##     `repro develop` in this directory, so CI clones these siblings at the
##     revisions this lock pins;
##   * `ci/test/scenarios.sh` builds the runner and backends from the checkouts
##     next to codetracer, and refuses one at another revision (unless
##     CT_SCENARIOS_OFF_PIN names that revision of it);
##   * `scripts/build-siblings.sh` (the GUI lane's `just build-siblings`) names
##     this lock as the provisioning source of every recorder it builds that
##     codetracer's own `repro.lock` does not pin, and
##     `ci/test/build-siblings-lane-locks-test.sh` fails when one is pinned
##     by neither lock;
##   * `ci/test/sibling-provisioning-test.sh` checks this lock against both.
##
## To move a pin: check the sibling out at the new revision next to codetracer
## (a published commit: CI clones it), run `repro lock refresh .` in this
## directory, and commit the lock. A sibling both locks pin (nim-pty, which `ct`
## also builds from) moves in both at once; the provisioning test holds them
## equal.
import repro_project_dsl

package codetracer_test_siblings:
  defaultToolProvisioning "path"
  uses:
    "DemoVideoScript-TermAssert"
    "DemoVideoScript-GuiAssert"
    "DemoVideoScript-Playwright"
    # Cloned by a workflow at an explicit ref; declared so a lock names it.
    "codetracer-cairo-recorder"
    "codetracer-cardano-recorder"
    "codetracer-circom-recorder"
    # The GUI lane builds these two through scripts/build-siblings.sh, so
    # they are pinned here like the other recorders it builds. Neither can
    # be declared in codetracer's own repro.nim: the evm recorder's provider
    # collides there with another recorder's, as the comment in that file
    # says, and noir is a fork built from source, not a package codetracer
    # is built from. ci/test/build-siblings-lane-locks-test.sh holds every
    # public repository build-siblings.sh builds to one of the two locks.
    "codetracer-evm-recorder"
    "noir"
    "codetracer-flow-recorder"
    "codetracer-fuel-recorder"
    "codetracer-leo-recorder"
    "codetracer-miden-recorder"
    "codetracer-move-recorder"
    "codetracer-php-recorder"
    "codetracer-polkavm-recorder"
    "codetracer-solana-recorder"
    "codetracer-ton-recorder"
    "codetracer-flame-demo"
    "codetracer-pm"
    "test-certificates-spec"
    "codetracer-example-recordings"
    # The editor flavours' plugins, loaded into Neovim and Emacs, not built:
    # `scenarios.sh run|lane nvim|emacs` refuses a checkout off these pins.
    "codetracer.el"
    "codetracer.nvim"
  build:
    # Nothing is built here: the siblings are consumed as source by the test
    # lanes. A package with no `build:` block is not solved, so the lock would
    # record nothing.
    discard
