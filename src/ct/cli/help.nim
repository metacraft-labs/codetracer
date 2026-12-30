import ../../common/tool_lookup
import
  std/[ osproc ],
  ../../common/[paths]

proc displayHelp*: void =
  # echo "help: TODO"
  let process = startProcess(resolvedTool(codetracerExe), args = @["--help"], options = {poParentStreams})
  let code = waitForExit(process)
  quit(code)
