## views/blessed_html.nim
## Compatibility re-export of pure Blessed-HTML sanitizer in `viewmodels/blessed_html.nim`
## so `codetracer_embed` never reaches `viewmodel/views/` (SDK facade boundary §3.2).

import ../viewmodels/blessed_html
export blessed_html
