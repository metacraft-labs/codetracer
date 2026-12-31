## Test support over `viewmodel/keymap/vim_import`.

import ../viewmodel/keymap/vim_import

func recognisedOptionLines*(imp: VimImport): int =
  ## `set` lines naming an option §6.1 recognises. Not "translated": see
  ## `ignoredOptionLines`.
  for o in imp.outcomes:
    if o.kind == lkSet and o.outcome == okOption: inc result
