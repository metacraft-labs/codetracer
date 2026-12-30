## navigation_guard_test.nim — what `index/navigation_guard` answers for each
## kind of address, without a window. That Electron asks the guard at all, for
## every window and every way of leaving the page, is held by
## `src/tests/gui/tests/session-chrome/navigation-guard.spec.ts` on the real app.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, under node).

import std/[strutils, unittest]
import ../index/navigation_guard

const
  Page = cstring"file:///opt/codetracer/index.html"
  WithinPage = cstring"file:///opt/codetracer/index.html#part"

suite "an address the page wants opened":
  test "web and mail addresses are asked about, in any case":
    check linkAnswer(cstring"https://example.invalid/a?b=c#d") == laAsk
    check linkAnswer(cstring"http://127.0.0.1:8080/") == laAsk
    check linkAnswer(cstring"HTTPS://EXAMPLE.INVALID/") == laAsk
    check linkAnswer(cstring"mailto:a@example.invalid?subject=b") == laAsk

  test "every other scheme is refused, and what is no address":
    for address in [cstring"file:///etc/hostname", cstring"FILE:///etc/hostname",
                    cstring"javascript:alert(1)",
                    cstring"data:text/html,hi", cstring"blob:https://example.invalid/1",
                    cstring"vscode://file/x", cstring"smb://host/share",
                    cstring"about:blank", cstring"devtools://devtools/x",
                    cstring"", cstring"relative/path", cstring"https://"]:
      checkpoint $address
      check linkAnswer(address) == laRefuse

  test "an address too long to be shown whole is refused":
    const Start = "https://example.invalid/"
    let longest = Start & repeat('a', MaxShownAddress - Start.len)
    check linkAnswer(cstring(longest)) == laAsk
    check linkAnswer(cstring(longest & "a")) == laRefuse
    check linkAnswer(cstring("mailto:" & repeat('a', MaxShownAddress) &
                             "@example.invalid")) == laRefuse

  test "a mail link opens a new address made of its recipients alone":
    for (address, opened) in {
        "mailto:a@example.invalid": "mailto:a@example.invalid",
        "MAILTO:a%40example.invalid,b+c@example.invalid":
          "mailto:a@example.invalid,b+c@example.invalid",
        "mailto:a@example.invalid?subject=x,attachment=file:///etc/hostname&body=y":
          "mailto:a@example.invalid",
        "mailto:a@example.invalid?attach=/etc/hostname&%62cc=b@example.invalid":
          "mailto:a@example.invalid"}:
      checkpoint address
      check linkAnswer(cstring(address)) == laAsk
      check openedAddress(cstring(address)) == cstring(opened)

  test "a mail link that is not plainly a list of recipients is refused":
    for address in ["mailto:", "mailto:?to=a@example.invalid", "mailto:a", "mailto:@b",
                    "mailto:a@", "mailto:a@b@c", "mailto:a@example.invalid,",
                    "mailto:a@example.invalid&attach=/etc/hostname",
                    "mailto:a@example.invalid%26attach=/etc/hostname",
                    "mailto:a%27b@example.invalid", "mailto:a%5Cx27@example.invalid",
                    "mailto:a@example.invalid%20%20%20,b@example.invalid",
                    "mailto:a@example.invalid%0Ab@example.invalid",
                    "mailto:%2561@example.invalid", "mailto:%E0%A4%A",
                    "mailto:a@example.invalid#b", "mailto://host/a@example.invalid",
                    "mailto:\u0430@example.invalid"]:
      checkpoint address
      check linkAnswer(cstring(address)) == laRefuse

  test "a long address is shown whole, in lines":
    let text = repeat('a', ShownLine) & repeat('b', ShownLine) & "c"
    check inLines(cstring(text)) ==
      cstring(repeat('a', ShownLine) & "\n" & repeat('b', ShownLine) & "\nc")
    check inLines(cstring"short") == cstring"short"

  test "what is shown is what would be opened, with nothing hidden":
    check openedAddress(cstring(" https://EXAMPLE.invalid/a\tb ")) ==
      cstring"https://example.invalid/ab"
    # U+0430 is the Cyrillic letter that looks like a Latin "a".
    check openedAddress(cstring("https://ex\u0430mple.invalid/")) ==
      cstring"https://xn--exmple-4nf.invalid/"
    check hostOf(cstring"https://trusted.invalid@other.invalid/") ==
      cstring"other.invalid"

suite "a frame inside the page":
  test "it may show what the page wrote into it, and no address":
    check frameMayLoad(cstring"about:srcdoc")
    check frameMayLoad(cstring"about:blank")
    for target in [Page, cstring"https://example.invalid/", cstring"data:text/html,hi",
                   cstring"about:srcdoc/other", cstring""]:
      checkpoint $target
      check not frameMayLoad(target)

suite "a permission a page asks for":
  test "our page may write to the clipboard":
    check mayHave(cstring"clipboard-sanitized-write", Page, true)

  test "nothing else is granted, to it or to any other":
    for permission in [cstring"clipboard-read", cstring"openExternal", cstring"media",
                       cstring"geolocation", cstring"notifications", cstring"fileSystem",
                       cstring"midi", cstring"hid", cstring""]:
      checkpoint $permission
      check not mayHave(permission, Page, true)
    check not mayHave(cstring"clipboard-sanitized-write", Page, false)
    check not mayHave(cstring"clipboard-sanitized-write", cstring"https://example.invalid/", true)
    check not mayHave(cstring"clipboard-sanitized-write", cstring"", true)

suite "a navigation of the page":
  test "the page may reload and move within itself":
    check staysOnPage(Page, Page)
    check staysOnPage(Page, WithinPage)
    check staysOnPage(WithinPage, Page)
    check staysOnPage(cstring"devtools://devtools/a", cstring"devtools://devtools/b")

  test "it may go nowhere else":
    for target in [cstring"file:///opt/codetracer/subwindow.html",
                   cstring"file:///opt/codetracer/index.html?other",
                   cstring"file:///etc/hostname", cstring"https://example.invalid/",
                   cstring"devtools://devtools/a", cstring"about:blank", cstring""]:
      checkpoint $target
      check not staysOnPage(Page, target)

  test "a page that is not ours is not kept either":
    check not staysOnPage(cstring"https://example.invalid/",
                          cstring"https://example.invalid/")
    check not staysOnPage(cstring"", Page)
