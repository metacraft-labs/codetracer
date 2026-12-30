## A ViewModel a web pane creates lazily and caches for the page must outlive
## the pane's root (`viewmodel/page_lifetime.createPageLived`).
##
## `ui/panel_host.render` renders a pane inside a root of its own and disposes
## that root before every re-render and on close. Since isonim `86ef4f0` a
## root created under an owner is that owner's child, so a ViewModel created
## by `withViewModel` inside the pane's root is disposed with it, while the
## page's cache (`vcsVMInstances`, `unifiedDiffVMInstances`, ...) keeps
## returning it. The first case measures that with the same ViewModel those
## caches hold; the others hold `createPageLived` to the old lifetime.

import std/unittest

import isonim/core/signals
import isonim/core/computation
import isonim/core/owner
import isonim/core/context
import isonim/viewmodel

import ../../page_lifetime
import ../../viewmodels/vcs_vm

suite "page-lived ViewModels outlive the pane that made them":

  test "a ViewModel made inside a pane's root dies with it (the hazard)":
    var cached: VCSVM
    var disposePane: proc()
    createRoot proc(dispose: proc()) =
      disposePane = dispose
      cached = createVCSVM()
    check not cached.isDisposed
    disposePane()
    check cached.isDisposed

  test "createPageLived keeps it past the pane root's dispose":
    var cached: VCSVM
    var disposePane: proc()
    createRoot proc(dispose: proc()) =
      disposePane = dispose
      cached = createPageLived(proc(): VCSVM = createVCSVM())
    disposePane()
    check not cached.isDisposed
    # Its own dispose still ends it.
    cached.dispose()
    check cached.isDisposed

  test "createPageLived keeps it past a re-run of the effect that made it":
    let trigger = createSignal(0)
    var made: seq[VCSVM]
    var disposeAll: proc()
    createRoot proc(dispose: proc()) =
      disposeAll = dispose
      createEffect proc() =
        discard trigger.val
        if made.len == 0:
          made.add createPageLived(proc(): VCSVM = createVCSVM())
    check made.len == 1
    trigger.val = 1
    check not made[0].isDisposed
    disposeAll()
    check not made[0].isDisposed
    made[0].dispose()

  test "createPageLived still sees the creator's context values":
    let key = createContext(0)
    var seen = -1
    createRoot proc(dispose: proc()) =
      key.provide(7)
      discard createPageLived(proc(): int =
        seen = useContext(key)
        0)
      dispose()
    check seen == 7
