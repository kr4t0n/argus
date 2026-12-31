# How an answer renders

Markdown, math, mermaid, HTML previews, images and file links, on the web
and in the native clients. Paths are relative to `apps/web/src/` unless they
name another client.

## Markdown and math

- `lib/markdown.ts` — the shared remark/rehype plugin sets for every
  `ReactMarkdown` surface (StreamViewer answers, ActivityPill
  thought/thinking/compact-summary, FileViewer `.md` preview): GFM +
  `remark-math`/`rehype-katex` for LaTeX. Single-dollar inline math is
  deliberately ON (Claude emits `$\pi_\theta$`-style inline math), so
  prose like "$5 and $10" can false-positive as math — accepted trade.
  remark-math recognizes only `$…$`/`$$…$$`, so `normalizeMathDelimiters`
  (same module) folds **Codex's `\[…\]`/`\(…\)` into them pre-parse** —
  every call site passes its source through it. Codex is the only CLI
  that emits brackets (24 display + 13 inline spans across a 2232-answer
  survey), and left alone they don't just show as literal brackets:
  markdown pairs the `_` subscripts inside as emphasis and eats them. A
  span converts only if it's *paired* (so CommonMark's escaped `\[` is
  safe, and a half-streamed opener stays raw then snaps into math),
  non-blank, `$`-free, blank-line-free, and outside fences/code spans —
  the last one is load-bearing: a real transcript had
  `find . \( -name "*.h" \)` inside a ```bash fence. All five guards cost
  zero conversions on the survey corpus. Keep in step with ArgusKit's
  `Engine/MathDelimiters.swift`. rehype-katex replaces math nodes *before* the `components` map
  runs, so `MarkdownCodeBlock` (custom `<pre>`) never sees equations;
  invalid TeX renders as red source text instead of throwing. GOTCHA:
  the app's `katex` dep (source of that CSS) must stay on the same
  minor as the `katex` that `rehype-katex` itself resolves (v7 pins
  `^0.16`) — KaTeX's markup/CSS contract shifts between 0.x minors, and
  a mismatched pair (markup 0.16 + CSS 0.18) renders every
  sub/superscript vertically collapsed. KaTeX CSS
  rides `index.css` (`@import 'katex/dist/katex.min.css'`), and
  `.markdown .katex-display` gets sideways overflow-scroll like tables.
  While a turn streams, an unclosed `$$` shows raw until the closing
  delimiter arrives, then snaps into rendered math — self-correcting.
  iOS counterpart: ArgusKit `Engine/MathDelimiters.swift` runs the same
  bracket normalization at the top of `MathSegments.split`, then
  `Engine/MathSegments.swift` +
  `Views/MathRender.swift` render `$$` display math natively via
  SwiftMath, and `Engine/InlineMath.swift` + `Views/InlineMathRender.swift`
  render inline `$…$` in plain paragraphs AND flat list items as
  baseline-aligned SwiftMath images inside hand-assembled Text (final
  answer only; nested-list/heading/quote/table math stays raw;
  deviations from the web's delimiter semantics documented in
  MathSegments). SwiftMath
  1.7.3 parses a smaller subset than KaTeX — `Engine/MathCompat.swift`
  rewrites the gap the models actually hit (`\big[`, `\operatorname`,
  `\dots`, `\lVert`, and the under/over annotations `\underbrace`,
  `\overbrace`, `\underset`, `\overset` → `\atop` stacks). SwiftMath has
  no extensible horizontal brace, so `\atop` can only put a *rule* under
  the base — a stray-looking line. `MathCompat.displaySegments` therefore
  splits an equation at **top-level** braces and `MathBlock` re-assembles
  it with a brace drawn as a SwiftUI `Shape` (parametric, so the stroke
  keeps constant weight at any width) on a shared math-baseline guide.
  Only top-level braces split — one nested in `\frac` can't be sliced out
  without breaking both halves, so it keeps the rule; `\underset`/
  `\overset` keep `\atop` too, since a centered stack is already correct
  for them. A formula
  that still fails parse renders as raw source in a code block,
  deliberately visible rather than mangled. GOTCHA: the parse is
  all-or-nothing — ONE unsupported command dumps the whole equation
  into the fallback, even when everything else in it is renderable.
  That's why the shim pays off: both real-corpus failures
  (`\underbrace`, `\underset`) used nothing else outside the subset.
  When adding a rewrite, check the target against SwiftMath's actual
  tables (`MTMathAtomFactory` + `MTMathListBuilder` string literals)
  rather than assuming KaTeX parity — `\atop` is supported, `\array`
  and `\substack` are not.

## Mermaid

- `lib/mermaid.ts` — lazy mermaid renderer for ```` ```mermaid ````
  fences, built in the same shape as `lib/shiki.ts`: a module singleton
  behind a dynamic `import()`, so the library stays out of the main
  bundle until a response actually contains a diagram. Verified: the
  entry chunk grows 1.92 kB raw / 0.65 kB gzip, and mermaid lands in its
  own lazily-imported chunks (`mermaid.core` ~147 kB gzip plus one per
  diagram type — a flowchart never pulls cytoscape). We render to an SVG
  string and inject it rather than routing through `HtmlPreview`: the
  iframe path would need mermaid off a CDN (breaking the air-gapped
  installs the Helm chart targets) or the whole library inlined into
  every `srcDoc`, re-parsed on each token while the answer streams.
  `securityLevel: 'strict'` is what makes injecting model-generated
  markup acceptable — mermaid DOMPurify-sanitizes its output and
  disables HTML labels and `click` bindings. **Never relax it to
  'loose'** for transcript content. GOTCHA: mermaid's config is a
  module-level global, not a per-render argument, so renders are
  serialized through one promise chain; two diagrams under different
  themes would otherwise race on it. GOTCHA: mermaid measures text to
  size nodes, so `fontFamily` has to match tailwind's `font-sans` or
  boxes come out visibly mis-fitted to their labels. YAML in a diagram
  (its frontmatter, or an `@{ … }` block) can't use aliases (`&name`,
  then `*name`): argus's mermaid is patched to refuse them, so on every
  client such a diagram is one that doesn't parse
  ([delivery](delivery.md#dependencies)). iOS counterpart:
  `apps/ios/Argus/Sources/Views/MermaidRender.swift` + a vendored copy
  of the same mermaid release, version-pinned to this dependency by
  `MermaidLockstepTests` (see [ios](ios.md#rendering)).

## The transcript viewer

- `components/StreamViewer.tsx` — the streaming display. Groups chunks by
  command, concatenates `delta`s, renders tool pills, stdout, errors, and a
  cursor while running. Final-answer markdown is rendered with the shared
  plugin sets from `lib/markdown.ts` (GFM + KaTeX math) and with
  `MarkdownCodeBlock` as the custom `<pre>` renderer. That component
  gives two fence languages a rendered view with a Source toggle,
  defaulting to rendered: ```` ```html ```` goes through the shared
  `HtmlPreview` component, and ```` ```mermaid ```` through
  `MermaidBlock` (see `lib/mermaid.ts`). Anything else is a plain
  `<pre>` with the copy button. NOTE: `sourceText` is extracted for
  *every* renderable language, not just HTML — the copy button falls
  back to it whenever the rendered view has unmounted the `<pre>`, so
  adding a third language means widening that memo too.
  `FileViewer`'s `.md` preview uses the same renderer with
  `htmlPreview={false}`, so mermaid diagrams in a previewed file render but
  ```` ```html ```` fences stay source (see the sandbox postures below).
  Both native file previews do the same through their `AnswerView` with
  `htmlPreview` off: iOS `FilePreviewSheet` (a Preview/Source toggle for
  `.md`, like `.html`) and Android `MarkdownFileView`.
  `MermaidBlock` is built around the fact that a fence streams in token
  by token: renders are debounced (~200 ms), a failed parse keeps the
  last good diagram rather than clearing it, and before anything parses
  it renders the ordinary `<pre>` instead. So a streaming block reads as
  source and snaps into a diagram when it completes, and a malformed one
  just stays source — there is deliberately no error state, matching how
  invalid TeX renders as visible source instead of throwing. GOTCHA:
  React's `useId()` emits ids like `:r3:` and mermaid feeds the id
  straight to `querySelector`, where the leading `:` parses as a
  pseudo-class and throws — `MermaidBlock` strips them.
  `HtmlPreview` has two sandbox postures keyed off its
  `autoHeight` prop. `FileViewer` (`.html` files) uses the strict
  `sandbox=""`: opaque origin, no scripts, sized by its container —
  remote-tree file content stays fully inert. That is also why an
  ```` ```html ```` fence inside a previewed `.md` file is NOT given the
  chat's scripted preview: a README from a cloned third-party repo is no
  more trusted than a `.html` file. The chat code-block path
  passes `autoHeight` and uses `sandbox="allow-scripts"`, so model-
  generated pages can run JS (Chart.js and other CDN-loaded libraries
  work). It deliberately does NOT add `allow-same-origin`: the frame is
  a unique opaque origin, so its scripts can't reach the dashboard's
  window, cookies, `localStorage`, or APIs. `allow-scripts` +
  `allow-same-origin` from our own origin is the one combination that
  escapes the sandbox into the user's session — we never grant it.
  Because an opaque origin blocks the parent from reading
  `contentDocument`, auto-height is no longer measured from outside:
  an injected bootstrap script postMessages its own `scrollHeight` and
  the parent (validating `event.source` identity — `event.origin` is
  `"null"`) grows the frame. Color-scheme injection follows the
  dashboard theme in both modes. Gotchas: (1) chat-path scripts can
  still reach the network — that's how CDN libs load, but it also means
  they could beacon out; accepted because the opaque frame holds no
  session or privileged data, and a no-network CSP is intentionally not
  injected since it would block those same libs. (2) While a final
  answer streams, `srcDoc` changes per token and the iframe reloads, so
  the bootstrap and any chart code re-run on each partial — noisy but
  isolated and harmless; it settles when the block completes.
  `components/MarkdownImage.tsx` is the custom `img` renderer for the
  same answer markdown — `![alt](path)` for a path inside the agent's
  workingDir fetches the real bytes over fs-read and renders them as a
  `data:` URL; anything else renders as inert alt text. See the
  "local images in answer markdown" gotcha for why.

## File links and images

- **`path:line` citations in markdown links**: CLI agents emit links like
  `[src/foo.go:123](src/foo.go:123)`. TWO layers conspire against these,
  and both must be handled (`StreamViewer.tsx`):
  1. react-markdown sanitizes hrefs *before* any custom `a` renderer
     runs — `defaultUrlTransform` keeps only http(s)/mailto/relative
     URLs, and `xxx.txt:1` parses as unknown scheme `xxx.txt:`, so the
     renderer receives `href=""` (and an empty-href anchor is a live
     link that reloads the current page — symptom: "clicking the link
     opened a new session"). `fileLinkUrlTransform` (passed via the
     `urlTransform` prop) rescues exactly the hrefs `splitLineSuffix`
     (`FileChips.tsx`) recognizes as `path:line`.
  2. The `a` renderer's own URL-scheme test would *also* misroute
     `xxx.txt:1` as an external anchor, so it strips the line suffix
     before testing and re-tests the bare path (keeps
     `http://localhost:3000` a real URL).
  Known miss: a dot-less, slash-less name like `Makefile:12` is
  indistinguishable from a URI scheme and renders as inert text. The
  line number rides on the file-tab entry (`fileTabsStore.ts`, not part
  of the tab key) and the viewer scrolls/highlights via shiki's
  per-line `.line` spans + the `.line-target` rule in `index.css`.
- **Local images in answer markdown**: agents emit
  `![Preview](/tmp/shot.png)` or `![x](docs/preview.png)` after writing a
  file. A markdown image's src is a *URL*, so the browser resolves it
  against the DASHBOARD's origin — never the agent's machine. Before
  `MarkdownImage.tsx` this produced a silent broken image: nginx answers
  `/tmp/shot.png` with the SPA fallback `index.html`
  (`deploy/web.nginx.conf`), which the browser can't decode as an image.
  The custom `img` renderer now splits three ways: a real URL is left to
  the browser (plus `referrerPolicy="no-referrer"`, since the model
  chose that third party); a path `toAgentRelative` resolves inside
  workingDir is fetched over fs-read and rendered as a `data:` URL; and
  everything else renders as inert alt text.
  The out-of-workspace case is NOT an oversight — the sidecar's fs jail
  (`resolvePath`, `internal/machine/fs.go`) refuses absolute paths and
  `..` escapes, so `/tmp/...` is unreadable by design. Widening that jail
  is a real security decision, not a bug fix: `/tmp` is world-writable,
  making the jail's EvalSymlinks check race-able by any local account,
  and fs-read runs OUTSIDE whatever sandbox the CLI runs under
  (`codex.go` `threadSandbox`), so a wider jail would hand a sandboxed
  agent a confused-deputy read primitive driven by its own output.
  The path to render such an image is to have the agent write it under
  workingDir. iOS counterpart: `Argus/Sources/Views/MarkdownImage.swift`
  — the same three-way split, classified by ArgusKit
  `FileReferences.imageSource` (tested), installed on `AnswerView` as
  BOTH MarkdownUI providers, because MarkdownUI has two image paths: a
  paragraph that is only an image goes through `ImageProvider` (a full
  view), an image inside a text run through `InlineImageProvider`
  (must return a bare `Image`). MarkdownUI GOTCHAS: (1) `makeImage`
  receives only the URL — alt text never reaches the provider, so the
  inert fallback shows the path where the web shows alt; (2) an inline
  provider that THROWS drops every inline image in that paragraph
  (MarkdownUI awaits the whole task group under one `try?`), so ours
  never throws — it returns a `photo` glyph; (3) `URL(string:)` fails on
  a source with spaces → the provider gets nil → inert. Tap (not
  double-tap) opens the file preview, matching FileChipsRow's touch
  idiom. Same settled-outcome cache (failures included, keyed on the
  turn's completedAt), lock-guarded rather than actor-isolated so the
  synchronous read in `body` compiles under either `View.body`
  isolation the toolchain assumes. GOTCHA: `MarkdownImage` caches by
  `(projectId, path, turn completedAt)`. The epoch matters — an agent
  that regenerates `preview.png` next turn emits the same path, and a
  path-only key would show the previous turn's bytes. FAILURES are
  cached too, not just successes: a path that isn't a readable image
  fails identically every time, and caching only successes made a
  missing file flicker loading→not-found on every remount. The
  trade-off is that a transient failure (machine offline) also sticks
  for that turn; a live turn re-reads when it settles into its own
  epoch.
