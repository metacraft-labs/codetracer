## One listener for the whole document: a click on a `javascript:` link is
## cancelled. It sits in the capture phase of `click` (a plain, Ctrl, Cmd or
## Shift click, and Enter on a focused link, which the browser turns into a
## click) and of `auxclick` (the middle button), before any listener a pane
## adds, and cancels the activation when the nearest link on the event's path
## (an HTML `<a>` or `<area>`, or an SVG `<a>`) has an address the browser
## reads as `javascript:`. An SVG link's address can be animated, so the
## animated one is judged too. Every other link is left alone.
##
## The view vocabulary already draws only http, https and mailto addresses as
## links (`markdown_blocks.linkTargetAllowed`); this covers markup drawn by
## anything else.

when not defined(js):
  {.error: "script_link_guard is for the renderer (JS backend) only".}

proc installScriptLinkGuard*() =
  ## Install the listener once; a second call does nothing.
  {.emit: """
  if (!document.ctScriptLinkGuard) {
    var guard = function (e) {
      var path = e.composedPath ? e.composedPath() : [e.target];
      for (var i = 0; i < path.length; i++) {
        var n = path[i];
        if (!n || n.nodeType !== 1) continue;
        var tag = n.localName;
        if (tag !== 'a' && tag !== 'area') continue;
        var seen = [n.getAttribute('href'), n.getAttributeNS('http://www.w3.org/1999/xlink', 'href')];
        if (n.href && typeof n.href === 'object') seen.push(n.href.animVal || null);
        seen = seen.filter(function (h) { return h !== null; });
        if (seen.length === 0) continue;
        for (var k = 0; k < seen.length; k++) {
          try {
            if (new URL(seen[k], document.baseURI).protocol === 'javascript:') e.preventDefault();
          } catch (_) { /* no address: the browser follows nothing */ }
        }
        return;
      }
    };
    document.addEventListener('click', guard, true);
    document.addEventListener('auxclick', guard, true);
    document.ctScriptLinkGuard = guard;
  }
  """.}
