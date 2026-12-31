## Test support over `viewmodel/viewmodels/editor_settings`.

import ../viewmodel/viewmodels/editor_settings

func withEditorKey*(text, key, value: string): string =
  ## `editorKeyEdit`'s text: the edited file, or `text` unchanged when the
  ## edit is refused.
  editorKeyEdit(text, key, value).text
