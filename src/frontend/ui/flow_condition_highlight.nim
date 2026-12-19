## Compatibility re-export wrapper for the shared ViewModel per-condition
## inline Flow highlight planner (`viewmodel/viewmodels/flow_condition_highlight`).
##
## Existing `ui/*` and GUI test imports continue compiling unchanged while
## Desktop GUI, LiveDiff, and CodeTracer TUI all consume ONE shared ViewModel
## implementation.

import ../viewmodel/viewmodels/flow_condition_highlight
export flow_condition_highlight
