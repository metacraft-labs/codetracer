## page_lifetime.nim
##
## A ViewModel a web pane creates lazily and keeps in a page-lived cache (a
## `*VMInstances` table, a `SessionViewModels` field, a module global) must
## not belong to the pane that happened to create it first.
##
## isonim `86ef4f0` makes a root created under an owner one of that owner's
## children, disposed with it. A pane's renderer runs inside the pane's root
## (`ui/panel_host.render`), and `render` disposes that root first every time
## it re-renders, and on close. A ViewModel created there and cached was
## therefore disposed while its cache kept handing it out. Before that commit
## such a root was not owned, so the ViewModel lived until its own dispose.
## `createPageLived` keeps that lifetime: it creates the ViewModel in a
## detached root, which still sees the creator's context values and error
## handlers.

import isonim/core/owner

proc createPageLived*[T](create: proc(): T): T =
  ## Run `create` in a detached root and return what it made. The root is
  ## never disposed by its creator; what `create` makes ends with its own
  ## dispose.
  var made: T
  createDetachedRoot proc(dispose: proc()) =
    made = create()
  made
