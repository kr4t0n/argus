# Argus — native iOS / iPadOS client

A native **SwiftUI** client for the Argus agent dashboard. It is a *thin
client*: it speaks the same NestJS REST API + Socket.IO `/stream`
namespace as the web app and never touches the Go sidecar.

> Status: **Feature-complete** (2026-07-17), all of it device-verified:
> streaming transcript + prompt queue + attachments, iPad three-column
> layout, inspector (Commits / Files / Terminal / Note /
> Diff), fleet + account panels, creation flows, APNs turn-completion
> alerts with **cross-device read-sync** (read a session anywhere, the
> phone banner withdraws), lock-screen **Live Activities**, and an
> interactive **terminal** (SwiftTerm) for projects with the PTY
> opt-in — same shell-access trust model as the web's Terminal pane.
> APNs needs the server's `APNS_*` env (repo-root `.env.example`);
> Simulator remote push needs an Apple silicon Mac. The whole codebase
> builds in **Swift 6 language mode** (strict concurrency).
>
> What remains is maintenance, not features: keep the TS ↔ Swift ports
> below in lockstep (hash-enforced for the context-window table), and
> re-capture fixtures when shared-types changes shape.

## Approach: hand-written mirror + captured fixtures (no codegen)

Swift models are **hand-written, decode-tolerant mirrors** of
`packages/shared-types` (`api.ts` / `protocol.ts` / `ws.ts`):

- unknown JSON fields are ignored (Codable default — never add strictness
  that rejects them; the server ships fields shared-types omits),
- string enums decode unrecognized values to `.unknown` instead of
  failing the payload,
- `ResultChunk` absorbs both wire dressings of the same row (WS relays
  carry `sessionId`/`isFinal` and numeric `ts`; REST rows drop those
  columns and serialize `ts` as an ISO string — and a stray `agentId`
  from an old server decodes as an ignored extra).

Contract confidence comes from **fixtures captured from a real server**:

```bash
# repo root; needs a running server + jq. Credentials fall back to
# ADMIN_EMAIL/ADMIN_PASSWORD in .env.
scripts/capture-client-fixtures.sh [--session <id>]
```

That writes sanitized responses (tokens redacted, long strings truncated)
into `packages/shared-types/fixtures/` (shared with the Android client's
`:core` tests — one capture keeps both mirrors honest), and
`FixtureDecodingTests` decodes every one of them in CI. **When
shared-types changes shape: re-run the capture script, run the tests,
commit the fixture diff.** Review the diff before committing — fixtures
can embed real prompt text and the repo is public.

## Layout

```
apps/ios/
├── ArgusKit/                     SwiftPM package — everything except UI
│   ├── Package.swift             iOS 17+ / macOS 14+, Swift 6 language mode
│   └── Sources/ArgusKit/
│       ├── Models/               DTO mirrors (JSONValue, enums, sessions, fleet, …)
│       ├── API/                  ArgusClient (URLSession), ServerConfig, TokenStore
│       ├── Realtime/             StreamClient — Socket.IO /stream → AsyncStream
│       └── Engine/               TranscriptState reducer, DeltaSplit, UsageParser,
│                                 ContextWindows (all pure + unit-tested)
└── Argus/                        SwiftUI app target (XcodeGen; .xcodeproj generated)
    ├── project.yml               targets, ATS exception, MarkdownUI + SwiftMath + ArgusKit deps
    ├── Resources/                mermaid.html + vendored mermaid.min.js (```mermaid answer blocks)
    └── Sources/
        ├── ArgusApp.swift        @main, root phase switch, scenePhase handling
        ├── AppModel.swift        auth, socket ownership, event routing, TokenBox
        ├── Stores.swift          FleetStore + SessionListStore (+ projectGroups)
        ├── SessionViewModel.swift per-session transcript state + actions
        └── Views/                Login, SessionList, Session (transcript+composer)
```

Ports that must stay in lockstep with their TS originals:

| Swift | TypeScript original |
| --- | --- |
| `Engine/DeltaSplit.swift` | `apps/web/src/lib/deltaSplit.ts` |
| `Engine/FileReferences.swift` | `apps/web/src/components/FileChips.tsx` helpers, plus the `img` source split in `apps/web/src/components/StreamViewer.tsx` |
| `Engine/MathSegments.swift` | `apps/web/src/lib/markdown.ts` delimiter rules (semantic port; deliberate deviations documented in the file) |
| `Engine/UsageMath.swift` | `packages/shared-types/src/usage.ts` |
| `Engine/ContextWindow.swift` | `packages/shared-types/src/contextWindow.ts` |
| `Engine/SessionMatch.swift` | `apps/web/src/lib/sessionMatch.ts` (⌘P ranking — weights, bonuses, tie-breaks) |
| `Engine/SearchSnippet.swift` | `renderSnippet` in `apps/web/src/components/CommandPalette.tsx` + `SEARCH_HL_START`/`SEARCH_HL_STOP` in `packages/shared-types/src/api.ts` |
| `Argus/Sources/Hotkeys.swift` | `apps/web/src/lib/hotkeys.ts` (chords, labels, scopes) |
| `Realtime/StreamClient.swift` events | `packages/shared-types/src/ws.ts` |
| `Models/*` | `packages/shared-types/src/{api,protocol}.ts` |
| `Argus/Resources/mermaid.min.js` | the `mermaid` version `apps/web` resolves in `pnpm-lock.yaml` (pinned by `MermaidLockstepTests`; re-vendor with `scripts/sync-ios-mermaid.sh`) |

## Build & test

Nothing here builds on Linux — Swift is authored on the dev box and
verified on macOS. **CI (`.github/workflows/ios.yml`, macOS runner) is
the primary verifier**: it runs `swift build` + `swift test` on every
push touching `apps/ios/`.

Locally on a Mac:

```bash
cd apps/ios/ArgusKit
swift build          # works with Command Line Tools alone
swift test           # needs full Xcode (Testing.framework ships in its SDK)
```

## Build & run the app (Xcode)

The Xcode project is **generated** from `Argus/project.yml` via
[XcodeGen](https://github.com/yonaskolb/XcodeGen) — reproducible, and the
`.xcodeproj` / `Info.plist` are never committed:

```bash
brew install xcodegen                 # once
cd apps/ios/Argus
xcodegen generate                     # → Argus.xcodeproj
open Argus.xcodeproj
```

Pick an **iPhone or iPad Simulator** destination and ⌘R. On the login
screen enter your server (e.g. `localhost:4000` — the Simulator shares
the Mac's network; scheme defaults to http for LAN/localhost hosts, ATS
allows cleartext) plus the seeded admin credentials. Re-run `xcodegen
generate` only after adding/renaming source files or editing
`project.yml`.

> **Signing:** none needed for the Simulator (`CODE_SIGNING_ALLOWED=NO`
> in project.yml). For a physical device, delete the two signing lines
> there and pick a team in Xcode → Signing & Capabilities (a free Apple
> ID works).
>
> **No Apple Developer account?** Everything except push works — the
> server runs with no `APNS_*` env set (push is a silent no-op) and the
> app is fully functional; the notifications toggle just never produces
> an alert. One catch on **physical devices** with free-Apple-ID
> signing: the generated `aps-environment` entitlement can fail
> provisioning ("profile doesn't support Push Notifications") — delete
> the `entitlements:` block from `project.yml` and re-run
> `xcodegen generate`. The Simulator is unaffected either way.

## Using ArgusKit

```swift
import ArgusKit

// Parse whatever the user typed; scheme is inferred (LAN hosts → http).
let config = ServerConfig.parse("192.168.1.20:4000")!

// Hold the JWT in MEMORY; TokenStore (Keychain) is only for persistence
// across launches. Never wire TokenStore.read as the per-request provider.
var token: String? = TokenStore.read(server: config.displayName)
let client = ArgusClient(baseURL: config.baseURL, tokenProvider: { token })

// Login → persist.
let login = try await client.login(email: email, password: password)
token = login.token
TokenStore.save(login.token, server: config.displayName)

// Load a session and build display turns.
let detail = try await client.getSession(id: sessionId, tailCommands: 20)
var transcript = TranscriptState(sessionId: sessionId)
transcript.applySnapshot(
    commands: detail.commands, chunks: detail.chunks, hasMore: detail.hasMore
)

// Live updates.
let stream = await StreamClient()
await stream.connect(baseURL: config.baseURL, token: login.token)
await stream.joinSession(sessionId)
for await event in await stream.events {
    switch event {
    case .chunk(let chunk):
        transcript.append(chunk: chunk)
    case .connected:
        // Socket.IO has no replay buffer — catch up over REST.
        let missed = try await client.getSessionChunks(
            id: sessionId, afterSeq: transcript.maxSeq
        )
        transcript.mergeBackfill(commands: missed.commands, chunks: missed.chunks)
    default:
        break
    }
    let turns = transcript.turns(agentType: session.cliType ?? "")
    // render…
}
```

Reconnect/lifecycle rules (mirror the web, plus mobile realities):

- `chunk` / `command:*` arrive only while subscribed to `session:{id}`;
  `session:status` arrives always (drives list dots + notifications).
- On socket reconnect: `getSessionChunks(afterSeq: transcript.maxSeq)`.
  That endpoint returns EVERY command in the session, not a window, so
  `mergeBackfill` filters the merge to turns the window already holds
  plus turns created while disconnected (the web's `sessionStore.backfill`
  rule) — merging it wholesale un-windows the tail and jumps the
  transcript to the top of the session.
- On app foreground (iOS suspends sockets): treat it as a cold start —
  full `getSession` snapshot via `applySnapshot`, then rejoin rooms.
  `seq` resets per command server-side, so the afterSeq heuristic only
  catches up the currently-streaming turn; the snapshot path is the
  robust one.

## Roadmap

- **Phase 0 (done):** ArgusKit foundations + fixtures + CI.
- **Phase 1 (done, runtime-verified):** SwiftUI app (XcodeGen target):
  server/login flow, project-grouped session list, streaming
  transcript, composer.
- **Phase 2 (done, runtime-verified):** iPad `NavigationSplitView` +
  inspector (files, commits, diffs), usage badge + context ring, model
  picker, prompt queue + drainer, attachments, fork/rename/archive,
  keyboard shortcuts.
- **Phase 3 (done):** machines panel, user panel
  (activity/usage/quota/extensions), project/session creation.
- **Phase 4 (done):** APNs push — server: `DeviceToken` table,
  `POST/DELETE /me/devices`, HTTP/2 APNs sender in the result-ingestor;
  iOS: registration + settings toggle + tap deep-link + on-screen
  suppression.
- **Post-Phase-4 (done):** inspector parity (Note tab, web tab
  order/gating) and the interactive terminal (SwiftTerm over the
  `terminal:*` socket events, lazy-opened per inspector).
- **Live Activity (done):** a lock-screen / Dynamic Island card for a
  running turn — session title, live tool count + last tool, on-device
  elapsed timer, resolving to ✓/✗. Starts when a turn begins in the
  viewed session or is submitted from the device; updates locally while
  the app is foregrounded, and via APNs `liveactivity` pushes (throttled
  server-side in the result-ingestor) once backgrounded. Both throttles
  are leading-edge + trailing-flush: the first update in a window goes
  out immediately, and one deferred update at window expiry carries
  whatever a burst left behind, so the card never sits stale mid-turn. The UI lives in
  the `ArgusWidgets` extension; `Shared/TurnActivityAttributes.swift` is
  the content-state wire contract with the server — field names must
  match `push.service.ts`. Without `APNS_*` configured the card still
  works while the app is open (plus a foreground reconcile fallback);
  locked-screen updates need the push credentials.
- **Read-sync (done):** reading a session on *any* client withdraws its
  completion banner from the phone — the banner mirrors the session's
  `unread` flag. Server: a silent background clear push at every
  `unread → false` transition (session opened, fresh turn superseding
  the result, cancel), gated on an in-memory outstanding-banner set so
  the hot ingest path pays a Set lookup. iOS: `UIBackgroundModes:
  remote-notification` (re-run `xcodegen generate` — Info.plist is
  generated), a background handler that removes the delivered
  notification by `sessionId`, a local removal when the session is
  read on-device, and a `refreshAll` sweep that catches whatever the
  best-effort background push misses (Apple throttles them and never
  delivers to force-quit apps).
- **Inspector Files/Commits polish (done):** both panels rebuilt to the
  web ContextPane's density — no `List` (its default row heights and
  separators read loose), fixed 24pt mono rows in a `LazyVStack`.
  Files is now a lazy-expanding tree (web FileTree port: depth-3
  prefetch per cold expansion, cache kept across collapse, gitignored
  eye toggle, branch badge, per-level inline error/"(empty)" rows)
  instead of the old drill-down-per-directory browser; Commits is
  one-line `sha · subject · age` rows under a branch-badge + refresh
  header (amber when detached). Size/mtime and author/date/copy-SHA
  moved to long-press menus — the touch equivalent of the web's
  tooltips.
- **Clone-failed toasts (done):** `session:clone-failed` was silently
  ignored; forking a session whose CLI-state clone fails now floats an
  amber toast (web SessionCloneFailedToasts parity: one per session,
  newest first, 8s auto-dismiss + manual dismiss, session title looked
  up at event time with id-prefix fallback) over the split view.
- **Explicit terminal lifecycle (done):** the Terminal tab no longer
  auto-attaches a PTY on visit — web TerminalPane parity: idle shows an
  "Open shell on \<machine\>" CTA, an open shell gets a close (power)
  button, a settled shell offers Dismiss / New shell. One deliberate
  divergence: the shell is still reaped when the inspector closes (the
  web leaves it running; on a phone an orphaned PTY has no re-attach
  surface).
- **Web-parity batch (done):** context ring learns Fable's 1M-default
  window — and the shared `contextWindow.ts` table is now hash-pinned
  by `ContextWindowLockstepTests` (+ an `ios.yml` trigger on that
  path), so the Swift mirror can never silently drift again; usage
  popover is an exact port of the web `UsageBreakdown` (ring-only
  header badge, totals inside); Codex renders its brand-blue Color
  glyph in light mode; surface greys pinned to the web's exact values
  (iOS's `tertiarySystemBackground` is *white* in light mode, which
  had made the inline-code chips and prompt bubble invisible); the
  compact Files tree / Commits log; clone-failed toasts.
- **Swift 6 (done):** ArgusKit, the app, and the widget extension all
  build in Swift 6 language mode. Exactly five justified escapes:
  `@preconcurrency` imports for SocketIO / UserNotifications /
  ActivityKit (un-annotated SDK surfaces), `nonisolated(unsafe)` on
  two documented-thread-safe formatter caches, and one
  `@unchecked Sendable` delegate bridge. The migration also caught the
  HTML sandbox's `decidePolicyFor` silently unbinding under newer SDKs
  (now the async form) and an Xcode asset-symbol collision
  (`agent-codex-color` → `agent-codex-brand`). Note: the newer local
  Xcode is stricter than CI's — build locally before merging
  concurrency-adjacent changes.
- **Session compaction (this):** a "Compact session" button in the
  context-ring popover (claude-code sessions only — codex/cursor print
  modes fake it, see
  [docs/internals/adapters.md](../../docs/internals/adapters.md#claude-codes-stream))
  sends `/compact` through the normal
  queue path; the transcript renders the compaction divider + the
  injected summary collapsed beneath it, and the ring snaps to the
  post-compaction context (`compact_boundary` postTokens) instead of
  waiting for the next turn's usage.
- **Enter-to-send (done):** a hardware keyboard's Enter sends the
  composer, Shift+Enter inserts a newline — the web Composer's rule,
  for the iPad Magic-Keyboard flow. `onKeyPress` sees only hardware
  events, so the on-screen return key still newlines; Return during
  IME composition confirms the marked text (first-responder
  `markedTextRange` check — the web's `isComposing` guard); ⌘↩ and
  ⌘. keep working.
- **LaTeX display math (this):** `$$…$$` blocks in the final answer
  render natively via SwiftMath (no webview) — ArgusKit's
  `MathSegments` splits the markdown around display-math blocks (code
  fences immune, unclosed `$$` stays raw while streaming) and
  `AnswerView` interleaves `MathBlock` views between Markdown segments;
  `MathCompat` first rewrites the KaTeX-isms that SwiftMath 1.7.3
  lacks (`\big[` sizing → dropped, `\operatorname` → `\mathrm`,
  `\dots`/`\lVert` aliases — all found the hard way on device; plus
  `\underbrace{X}_{Y}`/`\overbrace`/`\underset`/`\overset` → `\atop`
  stacks), and LaTeX still outside SwiftMath's subset falls back to raw
  source in a code block. The parse is all-or-nothing, so a single
  stray command costs the whole equation — which is what makes these
  rewrites worth their weight.
- **Horizontal braces (this):** `\atop` can only draw a *rule* under
  the base, which reads as a stray line, and SwiftMath has no
  extensible brace glyph to rewrite toward. So `displaySegments`
  splits the equation at top-level `\underbrace`/`\overbrace` and
  `MathBlock` re-assembles it with the brace drawn as a SwiftUI
  `Shape` — parametric rather than a stretched character, so the
  stroke keeps constant weight at any base width. Segments share a
  math-baseline alignment guide that mirrors
  `MTMathUILabel._layoutSubviews`, clamp included. Braces nested in
  another construct keep the rule (slicing one out of `\frac` would
  leave both halves unparseable), and every piece must parse on its
  own or the whole equation falls back to raw source.
- **Inline LaTeX (this):** plain paragraphs carrying `$…$` spans become
  `.inlineParagraph` segments (ArgusKit `InlineMath` scans with
  web/micromark parity — equal-length dollar runs, backtick code spans
  immune, `\$` escapes, including the accepted "$5 and then $10" false
  positive). `InlineMathParagraph` hand-assembles the paragraph as
  concatenated `Text`: prose runs via `AttributedString(markdown:)`
  (code accent + link color re-themed to match MarkdownUI), math runs
  as SwiftMath-rendered images sitting on the text baseline via
  `.baselineOffset(-descent)` (metrics read from
  `MTMathUILabel.displayList`), cached per (latex, appearance) in
  `MathImageRenderer`. Flat (unnested) list items get the same
  treatment via `.inlineList` — `InlineMathList` re-creates the
  theme's "•"/"n." markers — because Claude bullets math constantly
  and cmark eats raw list-item `_` subscripts as emphasis. Scope
  limits, deliberate: math inside nested lists / headings / quotes /
  tables stays raw dollars (per-block-type Text assembly isn't worth
  it yet), and the activity timeline's thinking text still renders
  raw (apply `MathSegments` in `ActivityViews.swift` if it grates).
- **Bracket delimiters (this):** Codex writes `\[…\]`/`\(…\)` where
  Claude writes dollars, so `MathDelimiters` folds the former into the
  latter at the top of `MathSegments.split` — everything downstream is
  unchanged. Rare per answer (24 display + 13 inline spans over a
  2232-answer survey) but a hard failure when it lands: without the
  pass the formula reaches cmark, which eats its `_` subscripts as
  emphasis. Only *paired* spans convert, so CommonMark's escaped `\[`
  survives and a half-streamed opener stays raw until its closer
  arrives; fences and code spans are immune (a real transcript had
  `find . \( -name "*.h" \)` in a ```bash block). Mirrors the web's
  `normalizeMathDelimiters` — keep the two in step.
- **Keyboard shortcut parity (this):** the web's bindings, on a hardware
  keyboard — ⌘P session switcher (ArgusKit `SessionMatch`, a tested port
  of the web ranker over the already-hydrated list), ⌘K transcript
  search (`ArgusClient.searchSessions` + `SearchSnippet` sentinel runs;
  opens the session at its tail — the matched-turn deep link needs the
  floating-window model the transcript engine doesn't have yet, see
  [docs/internals/ios.md](../../docs/internals/ios.md#keyboard)), ⌘B sidebar toggle (iPad), ⌘D archive toggle that stays on
  the session, ⌘/ shortcuts sheet rendered from the `Hotkeys` registry
  (also reachable from the keyboard glyph in the sidebar's account row),
  and Escape to leave the composer or close a preview. Global bindings
  are scene commands (`ArgusCommands`), session ones sit on views in
  `SessionView`; every chord is ⌘-only so Ctrl chords keep reaching the
  terminal's shell; type-to-focus is deliberately not ported (IME).
  `scripts/capture-client-fixtures.sh` now also captures
  `search-sessions.json` (committed, snippet text scrubbed to
  placeholders — the test checks the envelope and the repo is public);
  its decoding test is `.enabled(if:)` the file exists.
- **Mermaid diagrams (this):** ```mermaid fences in the final answer
  render as diagrams with a Source toggle, the same affordance as
  ```html — `MermaidBlock` hosts a WKWebView that loads the bundled
  `Resources/mermaid.html` once and pushes source + theme in through
  `window.argusRender`, so a light/dark flip redraws without reloading
  the runtime. The runtime is vendored (`Resources/mermaid.min.js`,
  the exact release the web app bundles) rather than fetched from a
  CDN, so air-gapped servers and offline phones still get diagrams;
  `MermaidLockstepTests` fails CI if it drifts from the web's
  resolved version, and `scripts/sync-ios-mermaid.sh` re-vendors it.
  Mermaid runs at `securityLevel: 'strict'` (DOMPurify, no HTML
  labels, no click bindings) and the frame cancels every navigation
  but its own load. A source that doesn't parse falls back to the
  plain code block — no error state, like unparseable LaTeX. Adding
  `Resources` to `project.yml` means **`xcodegen generate` is needed
  once**; a stale project ships without the runtime and the block
  degrades to source.
