## rich_html/zgui_adapter.nim
##
## Layer 3 — ZGUI Backend Adapter for CodeTracer's shared Rich HTML Renderer.
##
## Unlike GPUI and TUI (which consume Layer 2's `RichDisplayList`), `isonim-zgui`
## runs on ZGUI's Rust/Stylo CSS engine (`zgui_view::Dom`, via `zgui-nim-shim`).
## Therefore ZGUI's adapter sits directly on Layer 1 (`seq[RichNode]`):
##   * Emits a clean `ZguiCommandBatch` (1-to-1 with `isonim_zgui/bindings.nim`:
##     `zg_create_element`, `zg_create_text`, `zg_set_classes`,
##     `zg_set_attribute`, `zg_set_style_text`, `zg_insert`, `zg_install_stylesheet`)
##   * Also provides generic `mountRichNodes[R, N]` that drives ANY IsoNim
##     `ZguiRenderer` directly with zero shadow tree or style translation!
##   * Maps `img` -> `image`, `svg` -> `vector` (matching `isonim-zgui` shim rules).

import std/[strutils, tables]
import ./blessed_dom
import ./layout_engine

type
  ZguiCmdKind* = enum
    zckInstallStylesheet
    zckCreateElement
    zckCreateText
    zckSetClasses
    zckSetAttribute
    zckSetStyleText
    zckAppendChild

  ZguiCommand* = object
    kind*: ZguiCmdKind
    nodeId*: uint64
    parentId*: uint64
    tagOrKey*: string
    value*: string

  ZguiCommandBatch* = object
    rootId*: uint64
    nextNodeId*: uint64
    elementCount*: int
    textCount*: int
    commands*: seq[ZguiCommand]

func zguiElementTag*(htmlTag: string): string =
  ## Matches `isonim-zgui/src/isonim_zgui/renderer.nim`'s tag mapping.
  case htmlTag
  of "img": "image"
  of "svg": "vector"
  else: htmlTag

func zguiThemeStylesheet*(kind = rtkDark): string =
  ## Stylo CSS sheet expressing the exact same CodeTracer design tokens used by
  ## Layer 2 (`layout_engine.nim`) so ZGUI, GPUI, and TUI look visually unified.
  if kind == rtkDark:
    """
    article.ct-doc { background-color: #1b1b1b; color: #e4e4e7; padding: 24px 28px; font-family: "Space Grotesk", sans-serif; font-size: 15px; line-height: 1.48; }
    h1 { color: #f5f5f7; font-size: 26px; font-weight: 700; border-bottom: 1px solid #4a4a50; padding-bottom: 6px; margin-bottom: 12px; }
    h2 { color: #f5f5f7; font-size: 21px; font-weight: 700; border-bottom: 1px solid #323236; padding-bottom: 4px; margin-top: 14px; }
    pre.ct-code-block { background-color: #141416; border: 1px solid #323236; border-radius: 7px; padding: 12px 14px; font-family: "Space Mono", monospace; font-size: 13px; }
    code { background-color: #2a2a30; color: #7dd3fc; border-radius: 4px; padding: 1px 5px; font-family: "Space Mono", monospace; }
    blockquote { background-color: #242424; border-left: 4px solid #818cf8; border-radius: 6px; padding: 10px 14px; }
    table.ct-bh-table { width: 100%; border: 1px solid #4a4a50; border-radius: 6px; background-color: #242424; }
    th { background-color: #2a2a2d; color: #f5f5f7; font-weight: 700; padding: 7px 10px; }
    td { padding: 7px 10px; border-top: 1px solid #323236; }
    .ct-bh-badge { border-radius: 999px; padding: 2px 7px; font-size: 12px; font-weight: 700; }
    .ct-card, .ct-event-card { background-color: #242424; border: 1px solid #323236; border-radius: 8px; padding: 14px 16px; margin-bottom: 12px; }
    """
  else:
    """
    article.ct-doc { background-color: #f7f6f4; color: #262523; padding: 24px 28px; font-family: "Space Grotesk", sans-serif; font-size: 15px; line-height: 1.48; }
    h1 { color: #181715; font-size: 26px; font-weight: 700; border-bottom: 1px solid #a8a49c; padding-bottom: 6px; margin-bottom: 12px; }
    h2 { color: #181715; font-size: 21px; font-weight: 700; border-bottom: 1px solid #d4d0c8; padding-bottom: 4px; margin-top: 14px; }
    pre.ct-code-block { background-color: #efeeec; border: 1px solid #d4d0c8; border-radius: 7px; padding: 12px 14px; font-family: "Space Mono", monospace; font-size: 13px; }
    code { background-color: #e7e5e0; color: #0369a1; border-radius: 4px; padding: 1px 5px; font-family: "Space Mono", monospace; }
    blockquote { background-color: #ffffff; border-left: 4px solid #4f46e5; border-radius: 6px; padding: 10px 14px; }
    table.ct-bh-table { width: 100%; border: 1px solid #a8a49c; border-radius: 6px; background-color: #ffffff; }
    th { background-color: #eae7e1; color: #181715; font-weight: 700; padding: 7px 10px; }
    td { padding: 7px 10px; border-top: 1px solid #d4d0c8; }
    .ct-bh-badge { border-radius: 999px; padding: 2px 7px; font-size: 12px; font-weight: 700; }
    .ct-card, .ct-event-card { background-color: #ffffff; border: 1px solid #d4d0c8; border-radius: 8px; padding: 14px 16px; margin-bottom: 12px; }
    """

proc lowerToZguiCommands*(nodes: seq[RichNode]; theme = rtkDark;
                          includeStylesheet = true): ZguiCommandBatch =
  ## Lower sanitized Layer 1 `RichNode` tree into an ordered `zgui-nim-shim` DOM
  ## command batch ready for `ZguiRenderer` replay or headless Stylo benchmarking.
  result = ZguiCommandBatch(
    rootId: 1'u64,
    nextNodeId: 2'u64,
    commands: newSeqOfCap[ZguiCommand](nodes.len * 4 + 8),
  )
  if includeStylesheet:
    result.commands.add ZguiCommand(
      kind: zckInstallStylesheet,
      nodeId: result.rootId,
      tagOrKey: "codetracer-rich-html",
      value: zguiThemeStylesheet(theme),
    )

  proc emitNode(batch: var ZguiCommandBatch; n: RichNode; parentId: uint64) =
    let id = batch.nextNodeId
    inc batch.nextNodeId
    case n.kind
    of rnkText:
      inc batch.textCount
      batch.commands.add ZguiCommand(kind: zckCreateText, nodeId: id, value: n.text)
      batch.commands.add ZguiCommand(kind: zckAppendChild, parentId: parentId, nodeId: id)
    of rnkElement:
      inc batch.elementCount
      batch.commands.add ZguiCommand(kind: zckCreateElement, nodeId: id,
                                     tagOrKey: zguiElementTag(n.tag))
      if n.classes.len > 0:
        batch.commands.add ZguiCommand(kind: zckSetClasses, nodeId: id,
                                       value: n.classes.join(" "))
      if n.tone.len > 0:
        batch.commands.add ZguiCommand(kind: zckSetAttribute, nodeId: id,
                                       tagOrKey: "data-tone", value: n.tone)
      for k, v in n.attrs:
        batch.commands.add ZguiCommand(kind: zckSetAttribute, nodeId: id,
                                       tagOrKey: k, value: v)
      if n.inlineStyle.len > 0:
        var css = ""
        for idx, sp in n.inlineStyle:
          if idx > 0: css.add "; "
          css.add sp.prop & ":" & sp.val
        batch.commands.add ZguiCommand(kind: zckSetStyleText, nodeId: id, value: css)
      for ch in n.children:
        emitNode(batch, ch, id)
      batch.commands.add ZguiCommand(kind: zckAppendChild, parentId: parentId, nodeId: id)

  for n in nodes:
    emitNode(result, n, result.rootId)

proc mountRichNodesToZgui*[R, N](r: R; nodes: seq[RichNode]; parent: N) =
  ## Direct IsoNim `ZguiRenderer` bridge (`createElement`, `createTextNode`,
  ## `setAttribute`, `appendChild`) with zero intermediate allocations.
  mixin createElement, createTextNode, setAttribute, appendChild
  proc mountOne(n: RichNode; p: N) =
    case n.kind
    of rnkText:
      let t = r.createTextNode(n.text)
      r.appendChild(p, t)
    of rnkElement:
      let el = r.createElement(zguiElementTag(n.tag))
      if n.classes.len > 0:
        r.setAttribute(el, "class", n.classes.join(" "))
      if n.tone.len > 0:
        r.setAttribute(el, "data-tone", n.tone)
      for k, v in n.attrs:
        r.setAttribute(el, k, v)
      if n.inlineStyle.len > 0:
        var css = ""
        for idx, sp in n.inlineStyle:
          if idx > 0: css.add "; "
          css.add sp.prop & ":" & sp.val
        r.setAttribute(el, "style", css)
      for ch in n.children:
        mountOne(ch, el)
      r.appendChild(p, el)
  for n in nodes:
    mountOne(n, parent)
