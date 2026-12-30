## tui/host/about_host.nim — the license notices Help > About CodeTracer shows
## in the terminal (codetracer-pm GUI/About-Dialog.md).
##
## `app/` reads no file, so the runtime asks the host for the notices each
## time the dialog opens (`TuiRuntime.aboutNotices`). The reader is the native
## front ends' one (`viewmodel/host/native_notices`): the installed share
## directory beside `bin/`, then the checkout a development build came from.

import ../app/runtime
from ../../viewmodel/host/native_notices import loadNotices

proc wireAbout*(rt: TuiRuntime) =
  ## Give `rt` its reader of the About dialog's license notices.
  rt.aboutNotices = loadNotices
