// What the default debugging layout's frame must share with the app's window,
// checked in the page the DOM arm draws (`capture-dom.mjs --assert app-chrome`).
//
// The story-parity DOM arm is the reference every other renderer is compared
// to, so a frame that drifts from the app makes every arm "match" something
// no user sees. That happened: `storybook/stories/lib/surfaces.js` transcribed
// the caption bar by hand from the markup the app had before the bar moved to
// IsoNim, and its tabs had no pin. The captures drew every debugger control as
// an outlined square, the logo under the first one, the omnibox squeezed
// against the buttons, and tabs with a close but no pin -- none of which the
// app (or the deployed web build) draws.
//
// Each check names a property of the app's window, measured in the running
// app, that a hand-built copy loses:
//   - the toolbar is the IsoNim debug controls view (`.isonim-debug-controls`)
//     in the caption bar's host `#menu > #isonim-debug-controls`, which is
//     what the bar's styles (`menu_bar.styl`, `custom_components.styl`) are
//     scoped to; no toolbar button is drawn outside it;
//   - its buttons carry no outline (the bar's controls are borderless; the
//     icon-button outline skips them, `button.styl`) and each has its mark;
//   - the logo does not overlap the first control;
//   - the omnibox sits clear of the toolbar, right of its last button;
//   - every GoldenLayout tab is title, pin, close, in that order, and the pin
//     draws its icon (`injectPinButton`, ui/layout.nim).
//
// `appChromeFindings` runs in the page and answers a list of failures, empty
// when the frame matches; it must be self-contained (it is serialized).

export function appChromeFindings() {
  const failures = [];
  const fail = (what) => failures.push(what);
  const box = (el) => el.getBoundingClientRect();
  const overlaps = (a, b) => a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;

  const menu = document.querySelector("#menu");
  if (!menu) return ["no caption bar (#menu)"];
  const host = menu.querySelector(":scope > #isonim-debug-controls");
  const toolbar = host && host.querySelector(".isonim-debug-controls");
  if (!toolbar) fail("the toolbar is not the IsoNim debug controls view in #menu > #isonim-debug-controls");

  const strays = [...menu.querySelectorAll("button[id$='-image']")]
    .filter((b) => !b.closest(".isonim-debug-controls") && !b.closest("#menu-root"));
  if (strays.length) fail(`toolbar buttons outside the debug controls view: ${strays.map((b) => b.id).join(", ")}`);

  const buttons = toolbar ? [...toolbar.querySelectorAll(":scope > button[id$='-image']")] : [];
  if (toolbar && buttons.length < 12) fail(`the toolbar has ${buttons.length} controls, the app's has at least 12`);
  for (const b of buttons) {
    const cs = getComputedStyle(b);
    const widths = [cs.borderTopWidth, cs.borderRightWidth, cs.borderBottomWidth, cs.borderLeftWidth];
    const drawn = widths.some((w) => parseFloat(w) > 0) &&
      [cs.borderTopStyle, cs.borderLeftStyle].some((s) => s !== "none" && s !== "hidden");
    if (drawn) fail(`#${b.id} draws an outline (${widths.join(" ")} ${cs.borderTopStyle})`);
    const before = getComputedStyle(b, "::before");
    const marked = b.querySelector("svg") ||
      (before.content !== "none" && before.content !== "normal") ||
      (cs.backgroundImage && cs.backgroundImage !== "none");
    if (!marked) fail(`#${b.id} has no mark`);
  }

  const logo = menu.querySelector("#menu-logo-img, #menu-root");
  if (logo && buttons.length && overlaps(box(logo), box(buttons[0]))) {
    fail(`the logo overlaps #${buttons[0].id}`);
  }

  const omnibox = menu.querySelector("input[placeholder^='Navigate to file']");
  if (!omnibox) fail("no omnibox in the caption bar");
  else if (buttons.length) {
    const last = box(buttons[buttons.length - 1]);
    if (box(omnibox).left < last.right) {
      fail(`the omnibox starts at ${Math.round(box(omnibox).left)}px, inside the toolbar (its last control ends at ${Math.round(last.right)}px)`);
    }
  }

  const tabs = [...document.querySelectorAll(".lm_header .lm_tab")];
  if (!tabs.length) fail("no GoldenLayout tabs");
  for (const tab of tabs) {
    const kinds = [...tab.children].map((c) => c.className.split(/\s+/)[0]);
    const order = ["lm_title", "lm_pin_tab", "lm_close_tab"];
    if (kinds.join(" ") !== order.join(" ")) {
      fail(`tab "${tab.title}" is [${kinds.join(", ")}], the app's is [${order.join(", ")}]`);
      continue;
    }
    const pin = tab.querySelector(".lm_pin_tab");
    const pcs = getComputedStyle(pin);
    const icon = [pcs.backgroundImage, pcs.maskImage, pcs.webkitMaskImage].some((v) => v && v !== "none");
    if (box(pin).width === 0 || !icon) fail(`tab "${tab.title}": the pin draws no icon`);
  }
  return failures;
}
