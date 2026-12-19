## The Metacraft docs token layer ships from the design system; this module
## re-exports it and provides `bookCssOverrides`, which `polishRenderedHtml`
## injects after the base stylesheet so responsive and media rules always win
## the CSS cascade.
import metacraft_docs_theme
export metacraft_docs_theme

const bookCssOverrides* = """
/* CodeTracer book layout, article H1 hierarchy, code-block copy spacing, and mobile hygiene */
.docs-nav-section {
  margin-bottom: 0.65rem;
}

.docs-nav-section-title {
  margin: 0 0 0.28rem;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 0.4rem;
}

.docs-nav-section-title::after {
  content: "\25B8";
  font-size: 0.75em;
  opacity: 0.65;
}

.docs-nav-section-expanded > .docs-nav-section-title::after {
  content: "\25BE";
}

.docs-nav-item a {
  padding: 0.28rem 0.7rem;
  font-size: 0.85rem;
}

.ct-article-h1 {
  margin: 0 0 0.85rem;
  font-size: clamp(1.6rem, 3.2vw, 2.05rem);
  line-height: 1.2;
  letter-spacing: -0.025em;
  font-weight: 700;
  color: var(--docs-fg);
}

.docs-md-heading code,
.docs-nav-toc-item code {
  font-family: var(--docs-font-mono, ui-monospace, SFMono-Regular, Menlo, monospace);
  font-size: 0.88em;
  padding: 0.08em 0.32em;
  border-radius: 4px;
  background: var(--docs-bg-raised);
}

/* Prevent the floating Copy code button from overlapping the first line of code */
.docs-md-code-block {
  position: relative;
  max-width: 100%;
}

.docs-md-body pre,
.docs-md-code-fence,
.docs-code-block pre {
  padding-top: 2.35rem;
  overflow-x: auto;
  max-width: 100%;
  box-sizing: border-box;
}

.docs-md-body img,
.docs-md-image {
  max-width: 100%;
  height: auto;
  border-radius: 6px;
}

.docs-md-figure {
  position: relative;
  display: inline-block;
  max-width: 100%;
  box-sizing: border-box;
}

/* Keep narrow/vertical panel captures at comfortable native scale on desktop
   with the lightbox expand button anchored to the image's own top-right corner */
.docs-md-figure:has(> img[src*="vcs-panel.png"]) {
  display: block;
  width: fit-content;
  max-width: min(420px, 100%);
  margin: 1.25rem auto;
}

.docs-md-figure:has(> img[src*="diff-tab.png"]) {
  display: block;
  width: fit-content;
  max-width: min(680px, 100%);
  margin: 1.25rem auto;
}

.docs-md-body img[src*="vcs-panel.png"],
.docs-md-body img[src*="diff-tab.png"] {
  display: block;
  max-width: 100%;
  height: auto;
  margin: 0;
}

@media (max-width: 960px) {
  html,
  body {
    width: 100%;
    max-width: 100vw;
    overflow-x: clip;
  }

  .docs-frame {
    grid-template-columns: minmax(0, 1fr);
    width: 100%;
    max-width: 100vw;
    padding: 0;
    column-gap: 0;
    box-sizing: border-box;
    overflow-x: clip;
  }

  .docs-header {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.45rem 0.55rem;
    padding: 0.6rem 0.85rem;
    height: auto;
    min-height: 0;
    width: 100%;
    max-width: 100%;
    box-sizing: border-box;
  }

  .docs-logo-link {
    flex: 0 1 auto;
    width: auto;
    min-width: 0;
    padding-left: 0;
  }

  .docs-logo {
    width: 6.5rem;
    max-width: 104px;
    height: auto;
  }

  .docs-title {
    display: none;
  }

  .docs-header-nav {
    display: flex;
    flex-wrap: wrap;
    gap: 0.3rem;
    margin-left: auto;
    max-width: 100%;
    min-width: 0;
  }

  .docs-header-nav-btn {
    padding: 0.28rem 0.5rem;
    font-size: 0.76rem;
    height: auto;
    line-height: 1.25;
    white-space: nowrap;
  }

  .docs-search {
    flex: 1 1 100%;
    width: 100%;
    max-width: 100%;
    min-width: 0;
    order: 3;
    margin: 0;
  }

  .docs-search-input,
  .docs-search input {
    width: 100%;
    max-width: 100%;
    min-width: 0;
    box-sizing: border-box;
  }

  .docs-nav-drawer-toggle {
    display: inline-flex;
    align-items: center;
    justify-self: start;
    width: auto;
    height: auto;
    margin: 0.65rem 0.85rem 0;
    padding: 0.4rem 0.8rem;
    box-sizing: border-box;
  }

  .docs-main,
  .docs-main.docs-main--wide {
    grid-column: 1;
    width: 100%;
    max-width: 100%;
    min-width: 0;
    padding: 0.9rem 0.85rem 1.75rem;
    box-sizing: border-box;
  }

  .docs-main.docs-main--reference {
    padding: 0;
  }

  .docs-md-hero {
    padding: 1.25rem 0.95rem;
    max-width: 100%;
    box-sizing: border-box;
  }

  .docs-md-hero-title {
    font-size: 1.65rem;
    line-height: 1.2;
  }

  .docs-md-hero-actions {
    display: flex;
    flex-wrap: wrap;
    gap: 0.55rem;
  }

  .docs-md-card-grid,
  .docs-md-card-grid.docs-md-card-grid--compact {
    grid-template-columns: minmax(0, 1fr);
    gap: 0.75rem;
    width: 100%;
    max-width: 100%;
  }

  .docs-md-card {
    min-width: 0;
    max-width: 100%;
    box-sizing: border-box;
  }

  .docs-md-body,
  .docs-md-body p,
  .docs-md-body li,
  .docs-md-body h1,
  .docs-md-body h2,
  .docs-md-body h3,
  .docs-md-body h4,
  .docs-md-admonition {
    max-width: 100%;
    min-width: 0;
    box-sizing: border-box;
    overflow-wrap: anywhere;
  }

  .docs-md-code-block {
    width: 100%;
    max-width: 100%;
    min-width: 0;
    overflow: hidden;
  }

  .docs-md-body pre,
  .docs-md-code-fence {
    width: 100%;
    max-width: 100%;
    overflow-x: auto;
    -webkit-overflow-scrolling: touch;
  }

  .docs-md-body table {
    display: block;
    width: 100%;
    max-width: 100%;
    overflow-x: auto;
    -webkit-overflow-scrolling: touch;
    box-sizing: border-box;
  }

  .docs-md-body img,
  .docs-md-image,
  .docs-md-body img[src*="vcs-panel.png"],
  .docs-md-body img[src*="diff-tab.png"] {
    max-width: 100%;
    width: auto;
    height: auto;
  }

  .docs-need-help,
  .docs-footer,
  .docs-nav-adjacent {
    grid-column: 1;
    width: 100%;
    max-width: 100%;
    padding-left: 0.85rem;
    padding-right: 0.85rem;
    box-sizing: border-box;
  }
}

/* Reference-page mobile Menu bar + desktop back link (injected post-SSR by
 * polishRenderedHtml, so these rules live in bookCssOverrides after CSS purge). */
.docs-ref-mobile-bar {
  display: none;
}

.docs-ref-back-link {
  display: inline-flex;
  align-items: center;
  gap: 0.35rem;
  margin-bottom: var(--docs-space-3, 0.75rem);
  font-family: var(--docs-font-sans);
  font-size: 0.78rem;
  font-weight: 500;
  color: var(--docs-fg-muted);
  text-decoration: none;
}

.docs-ref-back-link:hover {
  color: var(--docs-link);
  text-decoration: none;
}

@media (max-width: 960px) {
  .docs-ref-nav {
    position: static;
    min-height: 0;
    max-height: none;
    overflow: visible;
    padding: 0.6rem 0.85rem;
    border-right: none;
    border-bottom: 1px solid var(--docs-border);
  }

  .docs-ref-mobile-bar {
    display: flex;
    align-items: center;
    gap: 0.65rem;
    width: 100%;
  }

  .docs-ref-mobile-toggle {
    display: inline-flex;
    align-items: center;
    gap: 0.38rem;
    padding: 0.4rem 0.8rem;
    border: 1px solid var(--docs-border);
    border-radius: var(--docs-radius-sm, 4px);
    background: var(--docs-bg-raised);
    color: var(--docs-fg);
    font-family: var(--docs-font-sans);
    font-size: 0.875rem;
    font-weight: 500;
    line-height: 1.25;
    cursor: pointer;
    appearance: none;
    -webkit-appearance: none;
    flex: 0 0 auto;
  }

  .docs-ref-mobile-toggle:hover {
    border-color: var(--docs-accent);
  }

  .docs-ref-mobile-title {
    font-family: var(--docs-font-sans);
    font-size: 0.86rem;
    font-weight: 600;
    color: var(--docs-fg);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    flex: 1 1 auto;
    min-width: 0;
  }

  .docs-ref-mobile-back {
    font-family: var(--docs-font-sans);
    font-size: 0.78rem;
    font-weight: 500;
    color: var(--docs-fg-muted);
    text-decoration: none;
    white-space: nowrap;
    flex: 0 0 auto;
  }

  .docs-ref-mobile-back:hover {
    color: var(--docs-link);
    text-decoration: none;
  }

  .docs-ref-nav:not([data-open="true"]) > :not(.docs-ref-mobile-bar) {
    display: none;
  }

  .docs-ref-nav[data-open="true"] {
    max-height: 70vh;
    overflow-y: auto;
    padding-bottom: 0.9rem;
  }

  .docs-ref-nav[data-open="true"] .docs-ref-back-link {
    display: none;
  }
}
"""

proc bookDocsTokensCss*(): string =
  metacraftDocsTokensCss()
