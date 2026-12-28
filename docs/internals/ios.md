# iOS app

`apps/ios`. Build, structure and the lockstep table are in
[its README](../../apps/ios/README.md). Math, mermaid and images shared with
the web are also in [rendering](rendering.md).

## ArgusKit and the wire

- `ArgusKit/` — SwiftPM package holding everything except UI: Codable
  DTO mirrors of shared-types, `ArgusClient` (REST), `StreamClient`
  (Socket.IO `/stream` → `AsyncStream`), and a pure transcript engine
  (`TranscriptState` + ports of `deltaSplit` / `parseUsage` /
  `contextWindow`). The SwiftUI app target arrives in Phase 1
  (XcodeGen-generated, never committed). See `apps/ios/README.md`.
- **No codegen, by decision.** An earlier OpenAPI-pipeline attempt
  (`feat/ios-native-client`, deprecated) fought swift-openapi-generator
  constantly. Instead the Swift models are hand-written and
  decode-tolerant (unknown fields ignored, open enums fall back to
  `.unknown`), and contract confidence comes from
  `scripts/capture-client-fixtures.sh`: it captures sanitized live-server
  responses into `packages/shared-types/fixtures/` — shared with the
  Android client's `:core` tests — which CI decodes on both platforms.
- **Runner-refactor posture** (docs/plan-agent-to-runners.md, complete):
  the Agent entity is retired, so there is no `agentId`, `AgentDTO`, or
  fleet-agents store on the client. Sessions carry their own
  `projectId`/`cliType`; `FleetStore.projectRef` resolves the
  `(machineId, workingDir)` pair; session creation is project-first;
  fs/git/note/progress/terminal panes are all project-addressed; the model
  picker is keyed (machineId, cliType); and queue reachability is
  machine-level. `ToleranceTests` still pins that a stray `agentId` from an
  older server decodes as an ignored extra field (never a decode failure) —
  keep that tolerance; never add strict decoding.
- Wire gotcha the fixtures encode: REST-served chunks drop
  `sessionId`/`isFinal` and serialize `ts` as an ISO string, while the WS
  `chunk` event relays the full wire shape with numeric millis; command
  rows carry a denormalized `usage` field shared-types omits.
  `ResultChunk`'s custom decoder + Codable's ignore-unknown default absorb
  all of this — don't add strict decoding.
- Same family: the finalize/cancel `command:updated` events carry a
  CommandDTO **without `attachments`** (bare `CommandService.toDto`).
  Any client that replaces its command row on that event wipes the
  turn's thumbnails — both stores merge instead (web
  `sessionStore.upsertCommand`, iOS `TranscriptState.upsert`), keeping
  existing attachments when an update arrives without them.

## Building in CI

- **Swift is CI-compiled.** The dev box is Linux (no toolchain), so
  `.github/workflows/ios.yml` — `swift build`+`swift test` for ArgusKit
  and an `xcodebuild` Simulator build for the app — IS the compiler for
  Swift changes. It runs on push to main/dev/`feat/ios-*`, on PRs, and
  via `workflow_dispatch` for refactor branches.
  **If you change a shared-types DTO, update the Swift mirror and
  re-capture the fixtures in the same PR.**
- Swift is authored on Linux but only compiles on macOS —
  `.github/workflows/ios.yml` (macOS runner, `swift build` + `swift
  test`) is the primary verifier, not the dev box.
- **iOS CI can break with no iOS commit.** Every SPM dependency in
  `apps/ios/Argus/project.yml` uses a floating `from:` range, and
  XcodeGen regenerates the `.xcodeproj` each run — so no `Package.resolved`
  survives and CI re-resolves to the newest in-range version *every
  time*. On 2026-08-27 SwiftTerm drifted 1.15.0 → 1.20.0, which attached
  a build-tool plugin (`SwiftTermBuildInfoPlugin`) to the library target;
  Xcode gates plugins behind an interactive trust prompt, so the
  headless build died at *plugin validation* — exit 65, before compiling
  anything. Hence `-skipPackagePluginValidation` on the xcodebuild step,
  which is the CI-correct posture regardless of version. Symptom to
  recognize: `Validate plug-in "…"` listed under "The following build
  commands failed" while the ArgusKit job stays green. If a *build*
  suddenly fails on an unrelated branch, diff the "Resolved source
  packages" block against the last green run before suspecting your
  code. Pinning the ranges is the real fix and is still open.

## Rendering

- **```` ```mermaid ```` answer blocks** render through `MermaidBlock`
  (`Argus/Sources/Views/MermaidRender.swift`): a WKWebView that loads
  the bundled `Resources/mermaid.html` once via `loadFileURL` and then
  pushes source + theme in through `window.argusRender`, so a theme
  flip redraws without re-parsing the runtime. The runtime is a
  **vendored `Resources/mermaid.min.js`** (3.2 MB, checked in) — the app
  can't take the npm dependency the web does, and loading it off a CDN
  would break air-gapped servers and offline phones. Same posture as
  the web: `securityLevel: 'strict'`, never `'loose'`; a source that
  doesn't parse falls back to the plain code block with no error state,
  and a changed source clears that fallback — a previewed `.md` file
  re-reads while an agent edits it, so one bad intermediate write must
  not pin the block to source (Android's `MermaidBlock` does the same).
  Every navigation but the initial file load is cancelled (async
  `decidePolicyFor`, same trap as StaticHtmlView). Lockstep with the
  web is version-pinned by `MermaidLockstepTests`, which reads the
  `version:"x.y.z"` literal out of the vendored bundle and compares it
  to the `apps/web` importer's resolved version in `pnpm-lock.yaml`;
  after bumping mermaid on the web, run `scripts/sync-ios-mermaid.sh`
  and commit the refreshed file. `project.yml` lists `Resources` with
  `buildPhase: resources` — adding it needed an `xcodegen generate`, so
  a stale local project silently ships without the runtime; the block
  then degrades to source (missing-resource fallback in
  `MermaidWebView.makeUIView`) rather than sitting empty.

## Keyboard

- **The composer's keyboard has exactly one exit: dragging the
  transcript.** The field is `axis: .vertical` for multi-line prompts, so
  its on-screen return key inserts a newline instead of submitting (the
  `.onKeyPress(.return)` send path sees *hardware* Enter only). SwiftUI
  dismisses on neither an outside tap nor a plain `ScrollView` drag by
  default, which left the keyboard with no exit at all on iPhone —
  `.scrollDismissesKeyboard(.interactively)` on the transcript is what
  provides one. Tap-to-dismiss was considered and rejected: a
  container-level tap gesture competes with the transcript's own targets,
  above all the `path:line` citation links `AnswerView` routes through
  `OpenURLAction`. If you ever add one, use `.simultaneousGesture`, never
  `.onTapGesture`, and device-test those citations with the keyboard up.
  Dismissing on send was also rejected for now — `send()` is shared by
  the queue-a-follow-up button and by two hardware-keyboard callers
  (⌘↩ and plain Enter), where dropping focus strands the next keystroke.
- **Hardware Shift+Return newlines are hand-fed.** A vertical-axis
  `TextField` only inserts newlines from the on-screen return key;
  returning `.ignored` from `onKeyPress` for a hardware Shift+Return
  does NOT fall through to a line break — SwiftUI just drops the event
  (found on a real iPad + Magic Keyboard). The composer's handler
  catches shift-only Return and calls `ComposerKeyboard.insertNewline()`,
  which reaches the UIKit first responder and replaces the selection
  with "\n" via `UITextInput.replace(_:withText:)` — caret placement
  and the binding update come free. Second trap on top: UIKit RESIGNS
  the field on a hardware Return/Shift+Return no matter what onKeyPress
  returns — `.handled` doesn't stop it (Apple Forums #760511 says
  as-designed; device-confirmed with both `insertText` and `replace`,
  so it's the keypress, not the edit API). The composer undoes exactly
  that one resign: the shift branch arms `refocusAfterNewline`, and an
  `onChange(of: composerFocused)` grabs focus back when the resign
  lands (async, after the key handler returns — a re-set inside the
  handler fires too early). The flag disarms on any focus change so it
  can never trap focus in the composer.
  Related: Caps Lock rides along in `press.modifiers` while latched, so
  the handler strips it before classifying — otherwise plain Return
  stops sending the moment Caps Lock is on.
- **Keyboard shortcuts mirror the web's registry, and are ⌘-only.**
  `Argus/Sources/Hotkeys.swift` is the counterpart of
  `apps/web/src/lib/hotkeys.ts` — same chords, labels and scopes, kept in
  step by hand (nothing hash-pins this pair). Every binding goes through
  `View.hotkey(_:)`, which takes a `HotkeyBinding`, so a raw
  `keyboardShortcut` call site is something the ⌘/ sheet
  (`ShortcutsHelpSheet`, rendered FROM the table) can never list. The
  mechanism differs by scope and the split is load-bearing: **global**
  bindings (⌘P / ⌘K / ⌘/) are scene commands (`ArgusCommands`, a
  `CommandMenu` on the `WindowGroup`) because a `.keyboardShortcut` on a
  view is inert whenever that view is off screen and the split view swaps
  its detail column; **session** bindings (⌘D / ⌘. / ⌘⏎) sit on views
  inside `SessionView`, so they are inert on the machine and account
  panes by construction. ⌘B rides the one explicit sidebar-toggle button
  in `MainSplitView`'s regular-width toolbar, so it is iPad-only by
  construction. The Ctrl form is never claimed: the web binds it and
  defers it while the terminal has focus, whereas here Ctrl+B / Ctrl+K /
  Ctrl+D simply reach SwiftTerm untouched — the same posture with no
  guard to maintain. The three overlays share ONE sheet keyed on
  `AppModel.paletteMode` (the web's `paletteStore.mode`), so another
  overlay's hotkey swaps the content in place instead of stacking a
  second sheet; `togglePalette` no-ops before login, which is how the
  scene commands stay inert on the login screen without observing
  `phase` from a `Commands` body. The iPad hold-⌘ HUD lists the scene
  commands, but treat the ⌘/ sheet, not the HUD, as the authoritative
  list. Verified on an iPad with a hardware keyboard (Sep 2026): the
  scene commands, ⌘B, the zero-size ⌘D button below and the Escape
  paths all dispatch. Still unverified: whether UIKit's text-editing ⌘B
  (bold) steals the sidebar toggle while the composer is focused.
- **Three things the first iPad pass found, and the shape of each fix.**
  (1) A sheet's body keeps rendering through its dismiss animation, and
  `paletteMode` is already nil by then — so `PaletteSheet` renders the
  LAST non-nil mode (`shown`) and `CommandPaletteSheet` takes its mode
  as a parameter instead of reading the store. Without that, closing
  the help sheet flashed the search palette on the way out, and closing
  ⌘K would have snapped to ⌘P rows mid-animation. Any future sheet keyed
  on a nullable store field needs the same latch. (2) The palette is a
  bare `ScrollView` on a translucent sheet surface, so the detail
  column's colours bled through it (a dark green) while the help
  sheet's `List` painted opaque grouped grey; `presentationBackground
  (Color(.systemGroupedBackground))` on `PaletteSheet` gives all three
  modes one surface. (3) `List(selection:)` in the split view writes a
  selection of its own (nil, or a neighbouring row) when the SELECTED
  row is deleted from its data, so archiving the open session with the
  project's eye toggle off yanked the detail column onto another
  session — the opposite of the web, where routing is URL-driven and
  the panel stays while the row disappears into the archive. On iOS
  the route IS the list selection, so the write is refused at the
  binding instead: `SessionView.archive()` calls `AppModel.pinRoute()`
  right before the upsert that deletes the row, and the sidebar's List
  is bound to `SessionSidebar.listSelection`, a filtered `Binding`
  whose setter drops writes while the pin (a 500 ms window) is in
  force. Reads are untouched, so programmatic navigation still
  highlights and pushes. Confirmed on the iPad: the row hides at once
  and the detail column stays. A time window rather than a "cleared after
  the list updates" flag because the write lands in a UIKit callback
  with no SwiftUI hook to clear on. A first cut kept the archived row
  rendered (dimmed) while selected to avoid the deletion altogether;
  it worked, but diverged visibly from the web, which hides the row at
  once. Moves are fine — rows re-sort on every status event and never
  jumped — only deletion of the selected row triggers the write.
- **⌘D is a zero-size `opacity(0)` button, Escape has three homes, and
  type-to-focus is deliberately not ported.** ⌘D lives in `SessionView`'s
  background rather than on the menu's Archive item: a real view in the
  hierarchy is the one binding mechanism proven on this client (⌘. and
  ⌘⏎ work the same way), whereas a `Menu` item's shortcut is only
  dispatched reliably while the menu is open. It is a toggle that STAYS
  on the session while the sidebar row disappears into the archive
  (web parity — the toolbar's archivebox badge reports the state and
  restores on tap; see the `pinRoute` entry above for how the route
  survives the row's deletion), and the header menu's Archive now
  stays put too; only the sidebar's swipe action still bounces, because
  there the row vanishes from under the finger. Escape: `.onKeyPress
  (.escape)` on the composer blurs it (IME-guarded like Return, and it
  never cancels — ⌘. is the only cancel, for the reason recorded in the
  web's Composer), and `.keyboardShortcut(.cancelAction)` on the
  Done/Cancel buttons of the file-preview, palette and help sheets — a
  key command rather than `onKeyPress`, because on iOS `onKeyPress` fires
  only on a FOCUSED view and a sheet with nothing focused would swallow
  the key. Type-to-focus: the web's version never inserts the character
  — the same keystroke lands in the newly focused textarea by itself —
  and that is what keeps IME composition and dead keys intact. On iOS a
  bare key with nothing focused reaches no view at all, so the only way
  to port it is to insert `press.characters` by hand, which is precisely
  the IME-breaking path the web refuses (a CJK user's first Pinyin letter
  would land as a raw Latin character before the field opened). Left out
  on purpose; revisit only with a focus-without-insert design and a
  device test under an IME.
- **⌘K opens the session at its TAIL, not on the matched turn.** The
  server endpoint is shared and free to reuse — `getSession` would only
  need the `aroundCommand` / `beforeCount` / `afterCount` query and a
  `hasMoreNewer` field — but `TranscriptState` has no floating-window
  model, and every live path assumes the window reaches the present:
  `upsert(command:)` appends any unknown turn, `append(chunk:)` accepts
  chunks for turns outside the window, `SessionView` sticks to the
  bottom of whatever window it holds, `start()` merges the tail on every
  appearance (a disjoint window trips the wipe-and-replace fallback and
  yanks the user off the turn), and `handleReconnect`'s afterSeq
  backfill accepts any turn newer than the newest held (the web's
  TAIL-window rule; the floating-window "never widen" branch has no
  counterpart). Porting the deep link
  means porting the web's three `hasMoreNewer` guards plus a
  `history?after=` pager and a jump-to-latest control (see the
  transcript window invariant in
  [sessions](sessions.md#the-transcript-window)), and calling the around
  endpoint without them fails silently, so the tail-only cut was chosen
  over a half-guarded middle. `SessionSearchHitDTO.commandId` is carried
  for that follow-up. `Engine/SessionMatch.swift` (⌘P ranking) and
  `Engine/SearchSnippet.swift` (`[[hl]]` sentinel runs) are lockstep
  ports listed in the README table. `search-sessions.json` is captured
  by the fixture script and its decoding test is `.enabled(if:)` the
  file exists, so CI stays green until someone runs the capture against
  a server with searchable sessions — do run it and commit the fixture.

## Sessions and the sidebar

- **Session view-model cache (stale-while-revalidate).** `AppModel`
  keeps `SessionViewModel`s alive across session switches (LRU, cap 8,
  never evicts the on-screen one, cleared on logout), so re-opening a
  recent session renders its transcript instantly instead of spinner +
  full tail refetch. A cached transcript is always suspect — off-screen
  sessions leave their WS room — so `SessionViewModel.start()` is
  idempotent: cold VMs full-load, loaded VMs *revalidate*: refetch the
  tail and MERGE it when the fresh window overlaps the cached commands
  (ids stay stable, scrolled-in older pages survive); a disjoint window
  (> 20 turns landed while away) falls back to wipe-and-replace, since
  merging it would leave a hole mid-transcript. App-foreground reuses
  the same path (`activeSession?.start()`), so foregrounding no longer
  blanks the transcript and resets scroll. Gotcha: `agentType` is
  frozen at VM init and keys the usage parsers, so the cache factory
  replaces a VM cached with the `"custom"` fallback once the real agent
  type is known (and conversely keeps a cached real type when the
  caller only knows `"custom"`).
- **Sidebar archive toggles — two look-alike keys, keep them distinct.**
  `SessionSidebar` mirrors the web's two independent archive controls,
  and their persistence keys are confusingly close: `argus.showArchived`
  is the wire-name misnomer (`showArchivedKey`) holding the SET of project
  keys whose archived *sessions* are revealed (the per-project eye,
  `uiStore.showArchived`); `argus.showArchivedProjectsGlobal`
  (`showArchivedProjectsKey`) is the single global boolean that hides
  archived *projects* (`uiStore.showArchivedProjects`). Archived-ness of a
  project rides on `ProjectGroup.archived` (from `ProjectDTO.archivedAt`);
  the orphan bucket is always `archived: false`. Because iOS groups are
  derived from sessions (no empty-project placeholders like the web), the
  hide toggle's count is over renderable archived *groups*, not project
  rows — an archived project with no sessions has no group and isn't
  counted, which is fine since it wouldn't render either way.

## Live file tabs

- **Live file tabs, iOS side**: same feature, different shape, because
  `FilePreviewSheet` is a MODAL SHEET with no cache — `@State result`
  dies on dismiss and only one file is open at a time. So none of the
  web's `revisions` / stamped-content bookkeeping is needed; the "only
  the focused file refetches" bound is structural. Three iOS-specific
  problems it does have, none of which are transcription:
  1. **`FSChangedPayload` has no timestamp** (`{path, machineId,
     workingDir}`) and is Equatable, so two consecutive writes to one
     directory are an identical value and `.onChange(of:)` — which fires
     only on inequality — swallows every repeat. Observers watch
     **`AppModel.fsChangeSeq`** and read the **`fsChanges`** batch. This
     also silently affected the inspector's file tree before the counter
     existed. *Second-order gotcha, found on device:* the counter must
     advance once per FLUSH, not per event. Bumping it per event let a
     burst advance it several times inside one SwiftUI frame, which
     trips the runtime fault `onChange(of: Int) action tried to update
     multiple times per frame`. `AppModel.scheduleFSFlush` accumulates
     into `pendingFSChanges` and publishes once per **time window**, so a
     burst is one observable update carrying every changed directory —
     which is why consumers iterate a batch instead of reading a single
     latest payload. A bare `Task { @MainActor in … }` hop is NOT a
     window and does not fix this: the event pump is
     `for await event in stream.events`, so every iteration is already a
     suspension point and a hop-scheduled flush just interleaves with the
     buffered events — one publish per event, fault unchanged. Cost a
     full device round trip to learn.
  2. **The project room is often not joined when the sheet opens.** Only
     `InspectorPane` joined it, and the inspector is
     `.inspector(isPresented:)` — routinely closed on iPhone. But the
     sheet also opens from chat citations / FileChips in `SessionView`,
     where nothing else holds the room. The sheet now joins it itself,
     which is only safe because `StreamClient` refcounts
     ([web](web.md#api-and-socket)).
  3. **`TextFileView` highlighted only on appear** (bare `.task`), so a
     refreshed file would render new text under the OLD file's colors —
     content and highlight are two separate arrays here, unlike the
     web's single shiki HTML blob. Now `.task(id: HighlightKey)`, which
     also folds in the former separate colorScheme observer.
  Scroll is held via `.scrollPosition(id:)` + `.scrollTargetLayout()`
  (iOS 17) rather than the web's `scrollTop` capture/restore.
  **Debounce windows on both clients are NON-RESTARTING, and that is
  load-bearing.** `schedule()` (web) and `scheduleRefresh()` (iOS) both
  early-return when a window is already open, rather than cancelling and
  re-arming. A restarting trailing debounce STARVES under exactly the
  conditions this feature exists for: the sidecar emits about every
  250 ms while an agent edits, the window is 400 ms, so every nudge
  would cancel the pending read and the refresh would only land once
  editing stopped — presenting as "auto-refresh doesn't work at all".
  The iOS port originally cancelled-and-re-armed and had precisely that
  symptom; if you touch either debounce, keep the early return.
