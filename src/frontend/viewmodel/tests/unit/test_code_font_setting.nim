## test_code_font_setting.nim — View > Fonts (D-81): the list of code faces,
## what a remembered choice reads back as, and the menu folder built from it.

import std/[strutils, unittest]

import ../../viewmodels/[code_font_setting, product_menu]

proc folderNamed(root: MenuItem; label: string): MenuItem =
  for c in root.children:
    if c.label == label: return c
  raise newException(KeyError, label)

suite "code font setting (D-81)":
  test "Space Mono is the default, then the seven asked for, in order":
    var labels: seq[string] = @[]
    for c in CodeFontChoices: labels.add c.label
    check labels == @["Space Mono", "Fira Code", "Silka Mono", "Commit Mono",
                      "Cascadia Code", "Victor Mono", "SF Mono",
                      "Recursive Mono"]
    check DefaultCodeFont == 0

  test "every stack ends in Space Mono, so a missing face draws the default":
    for i in 0 .. CodeFontChoices.high:
      check codeFontStack(i).endsWith("\"SpaceMono\"")
      check codeFontEditorFamily(i).endsWith("\"SpaceMono\", monospace")
    check codeFontStack(DefaultCodeFont) == "\"SpaceMono\""
    check codeFontStack(99) == codeFontStack(DefaultCodeFont)

  test "a remembered label reads back; anything else is the default":
    for i, c in CodeFontChoices:
      check codeFontIndexOfLabel(c.label) == i
    check codeFontIndexOfLabel("") == DefaultCodeFont
    check codeFontIndexOfLabel("Comic Sans") == DefaultCodeFont

  test "each choice has its own action and operation":
    for i, c in CodeFontChoices:
      check c.action == "aCodeFont" & $i
      check c.operation == "view.code-font-" & $i
      check codeFontIndexOfAction(c.action) == i
    check codeFontIndexOfAction("aTheme1") == -1

  test "View > Fonts lists every choice as a toggle, Space Mono ticked":
    let fonts = productMenuTree("p").folderNamed("View")
                                    .folderNamed(CodeFontMenuLabel)
    check fonts.children.len == CodeFontChoices.len
    for i, it in fonts.children:
      check it.label == CodeFontChoices[i].label
      check it.action == CodeFontChoices[i].action
      check it.checkable
      check it.checked == (i == DefaultCodeFont)
    # Space Mono is set apart from the others.
    check fonts.children[DefaultCodeFont].separatorAfter

  test "SF Mono, the Mac's own font, is offered on macOS only":
    let fonts = productMenuTree("p").folderNamed("View")
                                    .folderNamed(CodeFontMenuLabel)
    for i, it in fonts.children:
      if CodeFontChoices[i].source == cfsSystem:
        check it.os == OsMac
      else:
        check it.os == 0
