## The IsoNim Editor instance over CodeTracer's stories.
##
## CodeTracer is the editor's user project here: every story declared in
## `stories/codetracer_stories.nim` (the declaration StoryBook's story files
## are generated from) is a story of the editor, one story group per StoryBook
## section, the Agent Harbor prototypes first. A section of whole windows
## (Layouts) is a page group, listed under Pages and opened in the page
## preview; every other section is a component group (`editorKind`).
##
## How a story reaches the preview. The editor hands a project an element in
## its preview frame (`EditorWorkspace.previewMount`). The frame's document is
## the one `codeTracerPreviewDocument` writes: CodeTracer's own stylesheets,
## read from the production `index.html` exactly as StoryBook's
## `.storybook/appStyles.js` reads them, the StoryBook components bundle
## (`storybook/dist/components.js`, which builds each story's viewmodel and
## renders the production IsoNim view through `mountCodeTracerStory`) and
## `storybook/stories/lib/surfaces.js`, which frames a story by its kind. The
## mount runs `renderSurface` in the frame's own window, so a story's code
## sees the frame's document and window as it sees StoryBook's preview frame:
## the two surfaces render a story with the same code, styles and fixture.
##
## Served by `just isonim-editor-codetracer` (`scripts/isonim-editor-codetracer.sh`,
## which assembles the static tree these URLs name and runs IsoNim's editor
## server with its agent routes over this checkout).
##
## Preview theme: `?ctTheme=light` on the editor URL shows the stories in
## CodeTracer's light theme; the default is dark, as in StoryBook.

when not defined(js):
  {.error: "isonim_editor_codetracer.nim is the editor's browser entry point; compile with `nim js`".}

import std/[strutils, tables]

import isonim/core/[owner, signals]
import isonim/editor
import isonim/editor/browser

import stories/codetracer_stories

const
  editorId* = "codetracer-stories"
  editorTitle = "CodeTracer stories"
  catalogSource = "src/frontend/stories/codetracer_stories.nim"
  appIndexHtml = staticRead("index.html")
    ## CodeTracer's production page, the one source of its stylesheet list.

  # Where the static tree assembled by `scripts/isonim-editor-codetracer.sh`
  # serves what a preview frame loads. `/frontend`, `/public` and
  # `/libs/codetracer-design-system` are the paths StoryBook serves the same
  # directories at (`storybook/.storybook/main.ts`), so the app stylesheets'
  # relative font URLs resolve the same way in both.
  componentsBundleUrl = "/codetracer-storybook/components.js"
  surfacesModuleUrl = "/codetracer-storybook/lib/surfaces.js"

  # Match `frontend_imports.js` (noUiSlider v15 from `node_modules`) rather than
  # the legacy v14 vendored file in `public/third_party/`, so `.noUi-origin`
  # `width: 100%` + `-100%..0%` translation matches the desktop app identically.
  noUiSliderV15Script = staticRead("../../node_modules/nouislider/dist/nouislider.min.js")

  themeStylesheets = {"dark": "default_dark_theme_electron.css",
                      "light": "default_white_theme_electron.css"}.toTable
    ## The theme names CodeTracer's `loadTheme` resolves, as in
    ## `storybook/.storybook/appStyles.js` `CODETRACER_THEMES`.

proc attributeValue(tag, name: string): string =
  ## The value of attribute `name` in one HTML start tag, quoted with ' or ".
  let lower = tag.toLowerAscii
  var at = 0
  while true:
    at = lower.find(name & "=", at)
    if at < 0: return ""
    # Only a whole attribute name: preceded by whitespace.
    if at > 0 and lower[at - 1] in Whitespace:
      let start = at + name.len + 1
      if start < tag.len and tag[start] in {'"', '\''}:
        let close = tag.find(tag[start], start + 1)
        if close > start: return tag[start + 1 ..< close]
      return ""
    at += name.len

proc appStylesheets(html: string): seq[tuple[id, href: string]] =
  ## Every `<link rel="stylesheet">` of the app page, in order, with its href
  ## made root-relative the way `appStyles.js` `appHref` does (the page is
  ## served from the root in both StoryBook and this instance).
  var at = 0
  while true:
    let start = html.find("<link", at)
    if start < 0: break
    let stop = html.find('>', start)
    if stop < 0: break
    let tag = html[start .. stop]
    at = stop + 1
    if "stylesheet" notin attributeValue(tag, "rel").splitWhitespace: continue
    var href = attributeValue(tag, "href")
    if href.len == 0: continue
    while href.startsWith("./"): href = href[2 .. ^1]
    if not href.startsWith("/"): href = "/" & href
    result.add (attributeValue(tag, "id"), href)

const appLinks = appStylesheets(appIndexHtml)

static:
  # The page this instance mirrors must still declare its theme stylesheet;
  # without it every preview would render unstyled and this would not say so.
  var hasTheme = false
  for link in appLinks:
    if link.id == "theme": hasTheme = true
  doAssert hasTheme, "src/frontend/index.html no longer declares <link id='theme'>"

func frameHeight(kind: string): int =
  ## The component preview frame's height for a story kind. The detail and
  ## edit views size a preview frame to its content, and CodeTracer's surfaces
  ## fill their viewport (`100vh`), so the document fixes a height: the
  ## brief's `panel` size (760 x 640) for panels, a laptop height for whole
  ## layouts. A page story has no such height: see `codeTracerPreviewDocument`.
  case kind
  of "layout": 900
  of "panel": 640
  of "view": 480
  else: 320

proc codeTracerPreviewDocument*(story: CodeTracerStory; theme: string;
                                ifCondStyle = "background";
                                ifCondThickness = "2";
                                folding = "on";
                                gutterStyle = "nested";
                                foldVisibility = "always";
                                showVcs = "on";
                                showDiagnostics = "on";
                                page = false): string =
  ## The preview frame's document for `story` in `theme` (`dark`/`light`),
  ## stamped with CodeTracer's workspace theme and story-scoped settings so
  ## every story opens with zero FOUC.
  ## `page` is true when the story is opened as a page: the page preview's
  ## frame is the selected screen size (isonim-editor, "Screen-size pinned
  ## values"), so the document fills it instead of fixing its own height.
  let themeFile = themeStylesheets.getOrDefault(theme, themeStylesheets["dark"])
  let themeKey = if theme in themeStylesheets: theme else: "dark"
  let condStyle = if ifCondStyle == "underline": "underline" else: "background"
  let condThick =
    if ifCondThickness in ["1", "2", "3"]: ifCondThickness else: "2"
  let foldAttr = if folding == "off": "off" else: "on"
  let gStyle =
    if gutterStyle in ["rail", "nested", "ide-full", "compact"]: gutterStyle
    else: "nested"
  let foldVisAttr = if foldVisibility == "mouseover": "mouseover" else: "always"
  let vcsAttr = if showVcs == "off": "off" else: "on"
  let diagAttr = if showDiagnostics == "off": "off" else: "on"
  result = "<!doctype html><html data-codetracer-theme=\"" & themeKey &
    "\" data-ct-if-cond-style=\"" & condStyle &
    "\" data-ct-if-cond-thickness=\"" & condThick &
    "\" data-ct-folding=\"" & foldAttr &
    "\" data-ct-gutter-style=\"" & gStyle &
    "\" data-ct-fold-controls=\"" & foldVisAttr &
    "\" data-ct-gutter-git-changes=\"" & vcsAttr &
    "\" data-ct-gutter-diagnostics=\"" & diagAttr &
    "\"><head><meta charset=\"utf-8\">"
  for link in appLinks:
    var href = link.href
    if link.id == "theme":
      let slash = href.rfind('/')
      href = href[0 .. slash] & themeFile
    result.add "<link rel=\"stylesheet\" href=\"" & href & "\"" &
      (if link.id.len > 0: " id=\"" & link.id & "\"" else: "") & ">"
  let customH =
    if story.surface == "gutter-exploration" and story.fixture == "gallery": 840
    else: frameHeight(story.kind)
  let height = if page: "100%" else: $customH & "px"
  # Harness sizing only, as storybook/README.md allows: the frame's height,
  # no visual property.
  result.add "<style>html,body{margin:0;padding:0;height:" & height &
    ";overflow:hidden}</style>"
  result.add "<script>" & noUiSliderV15Script & "</script>"
  result.add "<script src=\"" & componentsBundleUrl & "\"></script>"
  result.add "<script type=\"module\">import { renderSurface } from \"" &
    surfacesModuleUrl & "\"; window.__ctRenderStory = renderSurface;</script>"
  result.add "</head><body></body></html>"

type StoryKey = tuple[group, name: string]

proc storyTable(sections: seq[CodeTracerStorySection]): Table[StoryKey, CodeTracerStory] =
  for section in sections:
    for story in section.stories:
      result[(section.group, story.name)] = story

func editorKind(section: CodeTracerStorySection): StoryKind =
  ## The editor kind of a section's stories, which decides the sidebar section
  ## they are listed in and the view that opens them (isonim-editor.md,
  ## "Sidebar drives view selection"). A section that is mostly whole windows
  ## (`layout` stories, such as Layouts) is a set of pages: it is listed under
  ## Pages and opens in the page preview, at a screen size with Fit and 100%.
  ## Every other section lists its stories as components, opened in the
  ## component detail view. The kind is the section's, not each story's: a
  ## story keeps its section's group either way, so its editor identity
  ## (group, name, kind) stays one story in one place.
  var windows = 0
  for story in section.stories:
    if story.kind == "layout": inc windows
  if windows * 2 > section.stories.len: skPage else: skComponent

proc storySettingsFor(story: CodeTracerStory): seq[WorkspaceSettingSpec] =
  ## Story-scoped settings attached ONLY to relevant stories (never crowding
  ## the global workspace top bar).
  if story.surface == "flow-if-expressions" or story.fixture == "noir-if-expressions":
    @[
      segmentedToggleSetting(
        key = "ifCondStyle",
        label = "If Highlight",
        options = [
          WorkspaceSettingOption(value: "background", label: "Background"),
          WorkspaceSettingOption(value: "underline", label: "Underline"),
        ],
        defaultValue = "background",
        reloadsPreview = false),
      searchableDropdownSetting(
        key = "ifCondThickness",
        label = "Border",
        options = [
          WorkspaceSettingOption(value: "1", label: "1px"),
          WorkspaceSettingOption(value: "2", label: "2px"),
          WorkspaceSettingOption(value: "3", label: "3px"),
        ],
        defaultValue = "2",
        reloadsPreview = false,
        visibleWhenKey = "ifCondStyle",
        visibleWhenValue = "underline"),
      segmentedToggleSetting(
        key = "folding",
        label = "Folding",
        options = [
          WorkspaceSettingOption(value: "on", label: "On"),
          WorkspaceSettingOption(value: "off", label: "Off"),
        ],
        defaultValue = "on",
        reloadsPreview = true),
    ]
  elif story.surface == "gutter-exploration":
    var res: seq[WorkspaceSettingSpec] = @[]
    if story.fixture != "gallery":
      res.add segmentedToggleSetting(
        key = "gutterStyle",
        label = "Gutter Style",
        options = [
          WorkspaceSettingOption(value: "rail", label: "Left Rail"),
          WorkspaceSettingOption(value: "nested", label: "Nested"),
          WorkspaceSettingOption(value: "ide-full", label: "Full IDE"),
          WorkspaceSettingOption(value: "compact", label: "Compact"),
        ],
        defaultValue = "nested",
        reloadsPreview = false)
    res.add segmentedToggleSetting(
      key = "folding",
      label = "Folding",
      options = [
        WorkspaceSettingOption(value: "on", label: "On"),
        WorkspaceSettingOption(value: "off", label: "Off"),
      ],
      defaultValue = "on",
      reloadsPreview = false)
    res.add segmentedToggleSetting(
      key = "foldVisibility",
      label = "Fold Icons",
      options = [
        WorkspaceSettingOption(value: "always", label: "Always"),
        WorkspaceSettingOption(value: "mouseover", label: "Hover"),
      ],
      defaultValue = "always",
      reloadsPreview = false)
    res.add segmentedToggleSetting(
      key = "showVcs",
      label = "VCS",
      options = [
        WorkspaceSettingOption(value: "on", label: "On"),
        WorkspaceSettingOption(value: "off", label: "Off"),
      ],
      defaultValue = "on",
      reloadsPreview = false)
    res.add segmentedToggleSetting(
      key = "showDiagnostics",
      label = "Diagnostics",
      options = [
        WorkspaceSettingOption(value: "on", label: "On"),
        WorkspaceSettingOption(value: "off", label: "Off"),
      ],
      defaultValue = "on",
      reloadsPreview = false)
    res
  elif story.surface == "flow-display-modes":
    @[
      segmentedToggleSetting(
        key = "folding",
        label = "Folding",
        options = [
          WorkspaceSettingOption(value: "on", label: "On"),
          WorkspaceSettingOption(value: "off", label: "Off"),
        ],
        defaultValue = "on",
        reloadsPreview = true),
    ]
  else:
    @[]

proc storyFolderPathsFor(story: CodeTracerStory): seq[string] =
  ## Multi-criteria sidebar folder taxonomy for CodeTracer stories.
  ## Places Omniscience stories under BOTH their functional category AND their
  ## editor backend (`Monaco` / `SharedEditor`) so reviewers can navigate by
  ## either axis.
  if story.surface == "gutter-exploration":
    result.add "Editor / Gutters"
  elif story.surface == "flow-if-expressions":
    result.add "Omniscience / If Expressions"
  elif story.surface == "flow-display-modes":
    if "Context Menu" in story.name:
      result.add "Omniscience / Interactions"
    else:
      result.add "Omniscience / Display Modes"
  elif story.surface == "livediff-noir":
    result.add "Omniscience / LiveDiff"
  elif story.surface in ["shader-omniscience", "shader-debug", "shader-workbench"]:
    result.add "Visual Replay / Shader Debugging"
    if story.surface == "shader-omniscience":
      result.add "Omniscience / Shader Debugging"
  if result.len > 0:
    if "(Monaco)" in story.name:
      result.add "By Editor Backend / Monaco"
    elif "(SharedEditor)" in story.name:
      result.add "By Editor Backend / SharedEditor"

proc storyGroups(sections: seq[CodeTracerStorySection]): seq[StoryGroup] =
  for index, section in sections:
    let kind = editorKind(section)
    var items: seq[StoryItem]
    for story in section.stories:
      items.add StoryItem(name: story.name, description: story.describe,
                          kind: kind, group: section.group,
                          settings: storySettingsFor(story),
                          folderPaths: storyFolderPathsFor(story))
    result.add StoryGroup(name: section.group, kind: kind,
                          expanded: index == 0,
                          description: section.description, items: items)

proc previewTheme(): string =
  var value: cstring
  {.emit: [value, " = (new URLSearchParams(window.location.search)).get('ctTheme') || '';"].}
  $value

proc syncLivePreviewIframes(ifCondStyle, ifCondThickness,
                            folding, gutterStyle, foldVisibility,
                            showVcs, showDiagnostics: string) =
  ## Propagate live CSS/DOM-driven workspace settings immediately to every
  ## currently displayed preview iframe without reloading Monaco/SharedEditor.
  let styleAttr = cstring(if ifCondStyle == "underline": "underline" else: "background")
  let thickAttr = cstring(if ifCondThickness in ["1", "2", "3"]: ifCondThickness else: "2")
  let foldAttr = cstring(if folding == "off": "off" else: "on")
  let gStyleAttr = cstring(
    if gutterStyle in ["rail", "nested", "ide-full", "compact"]: gutterStyle
    else: "nested")
  let foldVisAttr = cstring(if foldVisibility == "mouseover": "mouseover" else: "always")
  let vcsAttr = cstring(if showVcs == "off": "off" else: "on")
  let diagAttr = cstring(if showDiagnostics == "off": "off" else: "on")
  {.emit: ["""
    (function (s, t, fl, gs, fv, vcs, dg) {
      if (typeof document === 'undefined') return;
      var frames = document.querySelectorAll('iframe');
      for (var i = 0; i < frames.length; i++) {
        try {
          var doc = frames[i].contentDocument;
          if (doc && doc.documentElement) {
            doc.documentElement.setAttribute('data-ct-if-cond-style', s);
            doc.documentElement.setAttribute('data-ct-if-cond-thickness', t);
            doc.documentElement.setAttribute('data-ct-folding', fl);
            doc.documentElement.setAttribute('data-ct-gutter-style', gs);
            doc.documentElement.setAttribute('data-ct-fold-controls', fv);
            doc.documentElement.setAttribute('data-ct-gutter-git-changes', vcs);
            doc.documentElement.setAttribute('data-ct-gutter-diagnostics', dg);
          }
        } catch (e) {}
      }
    })(""", styleAttr, ", ", thickAttr, ", ", foldAttr, ", ", gStyleAttr, ", ",
            foldVisAttr, ", ", vcsAttr, ", ", diagAttr, ");"].}

proc mountInFrame(host: PreviewMountHost; story: CodeTracerStory;
                  ifCondStyle = "background";
                  ifCondThickness = "2";
                  folding = "on";
                  gutterStyle = "nested";
                  foldVisibility = "always";
                  showVcs = "on";
                  showDiagnostics = "on") =
  ## Frame `story` by its kind and mount it, in the preview frame's window.
  ## Disposes the story's viewmodels when the editor disposes the mount.
  let kind = story.kind.cstring
  let surface = story.surface.cstring
  let fixture = story.fixture.cstring
  let name = frameTitleOf(story).cstring
  let storyAttr = (story.surface & "/" & story.fixture).cstring
  let condStyleAttr = cstring(if ifCondStyle == "underline": "underline" else: "background")
  let condThickAttr = cstring(if ifCondThickness in ["1", "2", "3"]: ifCondThickness else: "2")
  let foldAttr = cstring(if folding == "off": "off" else: "on")
  let gStyleAttr = cstring(
    if gutterStyle in ["rail", "nested", "ide-full", "compact"]: gutterStyle
    else: "nested")
  let foldVisAttr = cstring(if foldVisibility == "mouseover": "mouseover" else: "always")
  let vcsAttr = cstring(if showVcs == "off": "off" else: "on")
  let diagAttr = cstring(if showDiagnostics == "off": "off" else: "on")
  let isCacheableLayout = story.kind == "layout"
  let cacheKey = cstring(
    story.surface & "|" & story.fixture & "|" & frameTitleOf(story) & "|" &
    $condStyleAttr & "|" & $condThickAttr & "|" & $foldAttr & "|" &
    $gStyleAttr & "|" & $foldVisAttr & "|" & $vcsAttr & "|" & $diagAttr)
  var container: RootRef
  var frameWin: RootRef
  {.emit: ["""
    (function () {
      const doc = """, host, """.ownerDocument;
      const win = doc && doc.defaultView;
      """, frameWin, """ = win;
      if (doc && doc.documentElement) {
        doc.documentElement.setAttribute('data-ct-if-cond-style', """, condStyleAttr, """);
        doc.documentElement.setAttribute('data-ct-if-cond-thickness', """, condThickAttr, """);
        doc.documentElement.setAttribute('data-ct-folding', """, foldAttr, """);
        doc.documentElement.setAttribute('data-ct-gutter-style', """, gStyleAttr, """);
        doc.documentElement.setAttribute('data-ct-fold-controls', """, foldVisAttr, """);
        doc.documentElement.setAttribute('data-ct-gutter-git-changes', """, vcsAttr, """);
        doc.documentElement.setAttribute('data-ct-gutter-diagnostics', """, diagAttr, """);
      }
      if (doc && doc.body) {
        // Reset body classes and stale floating tooltips before mounting into a reused shell.
        doc.body.className = '';
        doc.body.setAttribute('data-codetracer-story', """, storyAttr, """);
        var staleTips = doc.body.querySelectorAll('.ct-table-tooltip');
        for (var i = 0; i < staleTips.length; i++) staleTips[i].remove();
      }
      const cache = win && (win.__ctLayoutSurfaceCache ||= new Map());
      if (win && !win.__ctLayoutCacheCleanupInstalled) {
        win.__ctLayoutCacheCleanupInstalled = true;
        win.addEventListener('pagehide', function () {
          if (!win.__ctLayoutSurfaceCache) return;
          for (var el of win.__ctLayoutSurfaceCache.values()) {
            try { if (el && typeof el.__dispose === 'function') el.__dispose(); } catch (_) {}
          }
          win.__ctLayoutSurfaceCache.clear();
        });
      }
      if (""", isCacheableLayout, """ && cache && cache.has(""", cacheKey, """)) {
        var cached = cache.get(""", cacheKey, """);
        cache.delete(""", cacheKey, """);
        """, container, """ = cached;
        """, host, """.appendChild(cached);
        try {
          if (win && win.monaco && win.monaco.editor &&
              typeof win.monaco.editor.getEditors === 'function') {
            var eds = win.monaco.editor.getEditors();
            for (var ei = 0; ei < eds.length; ei++) {
              var dom = eds[ei].getDomNode && eds[ei].getDomNode();
              if (dom && dom.isConnected) eds[ei].layout();
            }
          }
          if (win) win.dispatchEvent(new win.Event('resize'));
        } catch (_) {}
        return;
      }
      const render = win && win.__ctRenderStory;
      if (typeof render !== 'function') {
        const note = doc.createElement('div');
        note.className = 'ct-editor-story-unavailable';
        note.textContent = 'The CodeTracer story harness did not load into the preview frame (' +
          '""", surfacesModuleUrl, """, """, componentsBundleUrl, """).';
        """, host, """.appendChild(note);
        return;
      }
      """, container, """ = render(""", kind, ", ", surface, ", ", fixture, ", ", name, """);
      """, host, """.appendChild(""", container, """);
    })();
  """].}
  onCleanup proc() =
    {.emit: ["""
      (function (el, win, cacheable, key) {
        if (!el) return;
        var canPark = cacheable && win && !win.closed &&
          el.childElementCount > 0 && !el.querySelector('[data-story-pending]');
        if (canPark) {
          var cache = (win.__ctLayoutSurfaceCache ||= new Map());
          try { if (el.parentNode) el.parentNode.removeChild(el); } catch (_) {}
          if (cache.has(key)) {
            var prev = cache.get(key);
            cache.delete(key);
            if (prev && prev !== el && typeof prev.__dispose === 'function') {
              try { prev.__dispose(); } catch (_) {}
            }
          }
          cache.set(key, el);
          while (cache.size > 8) {
            var oldestKey = cache.keys().next().value;
            var oldestEl = cache.get(oldestKey);
            cache.delete(oldestKey);
            if (oldestEl && typeof oldestEl.__dispose === 'function') {
              try { oldestEl.__dispose(); } catch (_) {}
            }
          }
          return;
        }
        if (typeof el.__dispose === 'function') {
          el.__dispose();
        }
      })(""", container, ", ", frameWin, ", ", isCacheableLayout, ", ", cacheKey, ");"].}

proc newCodeTracerEditorWorkspace*(): EditorWorkspace =
  ## The editor workspace over every declared CodeTracer story.
  let sections = codeTracerStorySections()
  let problems = validateStorySections(sections)
  if problems.len > 0:
    raise newException(ValueError, "invalid story declaration: " & problems.join("; "))
  let stories = storyTable(sections)
  let groups = storyGroups(sections)
  var groupKinds: Table[string, StoryKind]
  for group in groups: groupKinds[group.name] = group.kind
  let urlTheme = previewTheme()
  let initialTheme = if urlTheme in themeStylesheets: urlTheme else: "dark"
  var activeSettings = {
    "theme": initialTheme,
  }.toTable
  var activeStorySettings = initTable[StoryKey, Table[string, string]]()
  let forcedDefaults =
    if urlTheme in themeStylesheets: @["theme"]
    else: @[]
  let first = sections[0]

  # Only truly universal workspace-wide settings belong in the global top bar;
  # If-expression highlight style, border thickness, and code folding live as
  # story-scoped settings on the relevant stories (`storySettingsFor`).
  let workspaceSettingSpecs = @[
    lightDarkThemeSetting(defaultTheme = initialTheme),
  ]

  let onWorkspaceSettingChanged = proc(key, value: string) =
    activeSettings[key] = value

  let onStorySettingChanged = proc(story: StoryRef; key, value: string) =
    let sk: StoryKey = (story.group, story.name)
    var cur = activeStorySettings.getOrDefault(sk, initTable[string, string]())
    cur[key] = value
    activeStorySettings[sk] = cur
    syncLivePreviewIframes(
      cur.getOrDefault("ifCondStyle", "background"),
      cur.getOrDefault("ifCondThickness", "2"),
      cur.getOrDefault("folding", "on"),
      cur.getOrDefault("gutterStyle", "nested"),
      cur.getOrDefault("foldVisibility", "always"),
      cur.getOrDefault("showVcs", "on"),
      cur.getOrDefault("showDiagnostics", "on"))

  var cachedShellDocs = initTable[string, string]()

  let previewHook = proc(story: StoryRef; platform: Platform): ProjectPreview =
    let key = (story.group, story.name)
    # A story is previewed under the kind its group is listed with: a page in
    # the page preview, a component in the detail and edit views.
    if key notin stories or groupKinds.getOrDefault(story.group, skComponent) != story.kind:
      return ProjectPreview(status: ppsUnsupportedStory, story: story)
    let declared = stories[key]
    let storyVals = activeStorySettings.getOrDefault(key, initTable[string, string]())
    let theme = activeSettings.getOrDefault("theme", "dark")
    let folding = storyVals.getOrDefault("folding", "on")
    let isPage = story.kind == skPage
    let customH =
      if declared.surface == "gutter-exploration" and declared.fixture == "gallery": 840
      else: frameHeight(declared.kind)
    let heightKey = if isPage: "page" else: $customH
    let docKey = theme & "|" & heightKey & "|" & folding
    let shellDoc =
      if docKey in cachedShellDocs:
        cachedShellDocs[docKey]
      else:
        let built = codeTracerPreviewDocument(
          declared,
          theme = theme,
          ifCondStyle = "background",
          ifCondThickness = "2",
          folding = folding,
          gutterStyle = storyVals.getOrDefault("gutterStyle", "nested"),
          foldVisibility = storyVals.getOrDefault("foldVisibility", "always"),
          showVcs = storyVals.getOrDefault("showVcs", "on"),
          showDiagnostics = storyVals.getOrDefault("showDiagnostics", "on"),
          page = isPage)
        cachedShellDocs[docKey] = built
        built
    ProjectPreview(
      status: ppsRendered,
      story: story,
      title: story.group & " / " & declared.name,
      bodyText: declared.describe,
      documentHtml: shellDoc,
      reuseDocumentShell: true,
      metadata: StoryRenderMetadata(
        story: story, title: declared.name, sourceFile: catalogSource,
        fixtureName: declared.fixture, renderKind: declared.kind))

  let previewMount = proc(story: StoryRef; host: PreviewMountHost) =
    let key = (story.group, story.name)
    if key in stories:
      let storyVals = activeStorySettings.getOrDefault(key, initTable[string, string]())
      mountInFrame(
        host,
        stories[key],
        ifCondStyle = storyVals.getOrDefault("ifCondStyle", "background"),
        ifCondThickness = storyVals.getOrDefault("ifCondThickness", "2"),
        folding = storyVals.getOrDefault("folding", "on"),
        gutterStyle = storyVals.getOrDefault("gutterStyle", "nested"),
        foldVisibility = storyVals.getOrDefault("foldVisibility", "always"),
        showVcs = storyVals.getOrDefault("showVcs", "on"),
        showDiagnostics = storyVals.getOrDefault("showDiagnostics", "on"))

  newEditorWorkspace(
    title = editorTitle,
    storyGroups = groups,
    id = editorId,
    description = "CodeTracer's StoryBook stories, from their one declaration",
    initialView = evComponentDetail,
    initialStory = some(StoryRef(group: first.group, name: first.stories[0].name,
                                 kind: editorKind(first), index: 0)),
    previewHook = previewHook,
    previewMount = previewMount,
    # Web only: the stories render CodeTracer's web views.
    allowedPlatforms = {pbWeb},
    workspaceSettings = workspaceSettingSpecs,
    workspaceSettingsForcedDefaults = forcedDefaults,
    onWorkspaceSettingChanged = onWorkspaceSettingChanged,
    onStorySettingChanged = onStorySettingChanged,
    permissions = EditorWorkspacePermissions(readSource: true,
      writeSource: false, createStory: false, createVariant: false,
      duplicate: false, delete: false))

const
  previewViewportWidth* = 760
  previewViewportHeight* = 640
    ## The preview viewport the instance opens with: the brief's `panel` size,
    ## the size CodeTracer's panel stories are designed and reviewed at.
    ##
    ## Why not the editor's default (Desktop, 1440 x 900). In Comment and Edit
    ## mode the editor lays a story out at the viewport's width and, when that
    ## is wider than its centre column, scales the whole frame down to fit
    ## (`views/component_edit.nim`). At a laptop-sized window that is a scale
    ## of about 0.67, which draws CodeTracer's 12 px text at 8 px, where
    ## Chromium on Linux spaces the design-system face's glyphs unevenly
    ## ("need sinput"). The story is then not what StoryBook shows. At 760 px
    ## the frame fits the column and is drawn at its own size, so the preview
    ## a reviewer comments on is the StoryBook render
    ## (`tools/isonim-editor/smoke.mjs` compares the two). A viewport named on
    ## the URL (`?viewport=desktop`, `custom-<w>x<h>`) still wins, and a URL
    ## that opens a page story keeps the editor's default screen size, since
    ## a page is a whole window.

proc routeNamesViewport(): bool =
  var named = false
  {.emit: [named, " = (new URLSearchParams(window.location.search)).has('viewport') || /[#&?]viewport=/.test(window.location.hash);"].}
  named

when isMainModule:
  # Asked before mounting: the mounted editor writes its own state, viewport
  # included, into the URL.
  let viewportNamed = routeNamesViewport()
  let vm = mountEditor(newCodeTracerEditorWorkspace())
  if not viewportNamed and vm.activeView.val != evPagePreview:
    vm.changeViewport(makeCustomViewport(previewViewportWidth, previewViewportHeight))
