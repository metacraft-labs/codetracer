## filesystem_root_answer_test.nim
##
## Tests for ``FilesystemVM.applyRootAnswer``: the single entry point a host
## calls with what it currently knows about the root load (nothing yet, a
## tree, a failure, or a session with no project folder). The ViewModel
## decides which state the pane ends in; the host only reports facts.
##
## The ViewModel runs on its own here, with no host: each case builds a
## ``FileTreeRootAnswer`` the way a host would and checks the resulting
## ``loadingState`` / ``loadError`` / ``rootEntry`` / ``noProjectFolder``,
## plus the transitions a host goes through as answers arrive.
##
## Compile and run:
##   nim c -r src/tests/gui/tests/filesystem/filesystem_root_answer_test.nim

import std/[sets, unittest]
import vm_test_helpers
import isonim/core/[signals, computation, owner]
import isonim/viewmodel
import backend/backend_service
import backend/mock_backend
import store/types
import store/replay_data_store
import viewmodels/filesystem_vm

proc makeVM(): FilesystemVM =
  let mock = newMockBackendService(autoRespond = true)
  createFilesystemVM(createReplayDataStore(mock.toBackendService()))

proc entry(text, path: string; isFolder = false;
           children: seq[FilesystemEntryNode] = @[]): FilesystemEntryNode =
  FilesystemEntryNode(text: text, path: path, isFolder: isFolder,
                      diffClass: fdcNone, children: children)

proc sampleTree(): FilesystemEntryNode =
  ## A "source folders" container with two folders, so smart expansion of
  ## single-child chains adds nothing and every expanded path below comes
  ## from the answer's opened paths.
  entry("source folders", "", isFolder = true, children = @[
    entry("a", "/a", isFolder = true, children = @[entry("x.nr", "/a/x.nr")]),
    entry("b", "/b", isFolder = true, children = @[entry("y.nr", "/b/y.nr")]),
  ])

proc treeAnswer(opened: openArray[string] = []): FileTreeRootAnswer =
  FileTreeRootAnswer(hasTree: true, tree: sampleTree(),
                     openedPaths: toHashSet(opened))

suite "FilesystemVM applyRootAnswer: one answer each":

  test "no answer yet waits for the root load":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.applyRootAnswer(FileTreeRootAnswer())
      check vm.loadingState.val == lsLoading
      check vm.loadError.val == ""
      check not vm.noProjectFolder.val
      check vm.isEmpty.val
      dispose()

  test "a tree is shown, settled, with its opened folders expanded":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.applyRootAnswer(treeAnswer(["/b"]))
      check vm.loadingState.val == lsIdle
      check vm.loadError.val == ""
      check not vm.noProjectFolder.val
      check vm.rootEntry.val.children.len == 2
      check vm.isExpanded("/b")
      check not vm.isExpanded("/a")
      dispose()

  test "a failure ends the load with its message":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.applyRootAnswer(FileTreeRootAnswer(loadError: "cannot read /proj: EACCES"))
      check vm.loadingState.val == lsError
      check vm.loadError.val == "cannot read /proj: EACCES"
      check not vm.noProjectFolder.val
      check vm.isEmpty.val
      dispose()

  test "an empty failure message is not an answer: still waiting":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.applyRootAnswer(FileTreeRootAnswer(loadError: ""))
      check vm.loadingState.val == lsLoading
      check vm.loadError.val == ""
      dispose()

  test "no project folder is an empty project, not a load":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.applyRootAnswer(FileTreeRootAnswer(noProjectFolder: true))
      check vm.loadingState.val == lsIdle
      check vm.loadError.val == ""
      check vm.noProjectFolder.val
      check vm.isEmpty.val
      dispose()

suite "FilesystemVM applyRootAnswer: precedence and transitions":

  test "no project folder wins over a tree and a failure":
    # A folderless session's tree is the empty container, a perfectly good
    # tree; the pane must still say there is no project folder.
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      var answer = treeAnswer()
      answer.noProjectFolder = true
      answer.loadError = "stale failure"
      vm.applyRootAnswer(answer)
      check vm.noProjectFolder.val
      check vm.loadingState.val == lsIdle
      check vm.isEmpty.val
      dispose()

  test "a tree wins over a failure left from an earlier load":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      var answer = treeAnswer()
      answer.loadError = "stale failure"
      vm.applyRootAnswer(answer)
      check vm.loadingState.val == lsIdle
      check vm.loadError.val == ""
      check vm.rootEntry.val.children.len == 2
      dispose()

  test "waiting, then a failure, then a tree":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.applyRootAnswer(FileTreeRootAnswer())
      check vm.loadingState.val == lsLoading
      vm.applyRootAnswer(FileTreeRootAnswer(loadError: "no such folder"))
      check vm.loadingState.val == lsError
      check vm.loadError.val == "no such folder"
      vm.applyRootAnswer(treeAnswer())
      check vm.loadingState.val == lsIdle
      check vm.loadError.val == ""
      dispose()

  test "a tree, then no answer (session reset), waits again":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.applyRootAnswer(treeAnswer())
      vm.applyRootAnswer(FileTreeRootAnswer())
      check vm.loadingState.val == lsLoading
      check vm.isEmpty.val
      dispose()

  test "no project folder, then a tree, leaves the folderless state":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.applyRootAnswer(FileTreeRootAnswer(noProjectFolder: true))
      vm.applyRootAnswer(treeAnswer())
      check not vm.noProjectFolder.val
      check vm.loadingState.val == lsIdle
      dispose()

  test "re-applying a tree keeps folders the user expanded":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.applyRootAnswer(treeAnswer())
      vm.expandPath("/a")
      vm.applyRootAnswer(treeAnswer(["/b"]))
      check vm.isExpanded("/a")
      check vm.isExpanded("/b")
      dispose()
