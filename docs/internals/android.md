# Android app

`apps/android`. Build, pins, tests and the lockstep table are in
[its README](../../apps/android/README.md).

## Modules and layout

- Kotlin + Jetpack Compose, shaped like `apps/ios/`: `:core` is a **plain
  Kotlin/JVM module** (no Android plugin — the counterpart of ArgusKit,
  all testable without the SDK) and `:app` is the Compose application.
  Design, wire contract, lockstep table and
  phases: `docs/plan-android-native-client.md`; build/test/pins and the
  lockstep table: `apps/android/README.md`. `:core` is laid out as
  `model/` (DTO mirrors + `JsonSupport`), `api/` (`ArgusClient` on OkHttp,
  `ServerConfig`, `ApiError`), `realtime/` (`StreamClient` on
  socket.io-client-java → `Flow<ServerEvent>`, `ProjectRoomRegistry`) and
  `engine/` (the ArgusKit ports: `TranscriptEngine`, `DeltaSplit`,
  `UsageMath`, `ContextWindow`, the math trio, `FileReferences`,
  `ToolDisplay`, `DedicatedPanels`, `SessionMatch`, `SearchSnippet`, plus
  the Phase 2 additions `AnswerSegments`/`MarkwonMath`, `ProjectGroups`,
  `DiffLines`, `PromptQueue`, `RelativeTime` — pure and unit-tested so the
  app module carries only Compose).
- **`:app` mirrors the iOS app's shape**: `ArgusApplication` owns one
  process-scoped `AppModel` (phase, auth, socket + event pump on
  `Dispatchers.Main.immediate`, `FleetStore` / `SessionListStore` /
  `QueueStore` as `StateFlow`s, the LRU `SessionViewModel` cache with the
  idempotent stale-while-revalidate `start()`, and the app-wide queue
  drainer ported from the web). `ui/` is a phase switch → session list ↔
  one session, phone-only for now. Persistence is SharedPreferences (four
  small values), the JWT also sits in a `@Volatile` field for OkHttp's
  threads, and cleartext is allowed app-wide (the network security config
  can't carve out private ranges). Every decision is written up in
  `apps/android/README.md` "The app module".
- **The split layout is width-driven, not device-driven.** `ArgusApp`
  switches from the stack to the list-column split at 840dp (material
  "expanded"), and `SessionScreen` places the inspector beside the
  transcript at 900dp of session-area width, as a bottom sheet below
  that. Both are `BoxWithConstraints` checks, so a resized window or a
  foldable crosses them live; the session-list column's visibility
  (`AppModel.sidebarVisible`, Ctrl+B) is process state and survives the
  crossing.
- **Creation is project-first and the model editor is one composable.**
  `AppModel.createSession(machineId, workingDir, adapterType, title,
  modelSelection)` is the single creation call (the server upserts the
  Project row from the triple); `ui/create/CreateSheets.kt` holds both
  sheets, and `ModelSelectionForm` (extracted from `ModelPicker.kt`) is
  what the session picker AND both sheets embed — do not fork a second
  catalog editor. Routes are `Route.Session` / `Route.Machine` /
  `Route.User`; the list's machine and account rows navigate, and on a
  tablet all three render in the detail column.

## The `:core` module

- **Fixtures are shared with iOS.** `scripts/capture-client-fixtures.sh`
  (renamed from `capture-ios-fixtures.sh`) writes sanitized live-server
  responses to `packages/shared-types/fixtures/`, and BOTH
  `FixtureDecodingTests` (Swift, resolved from `#filePath`; no SwiftPM
  resource bundle any more) and `FixtureDecodingTest` (Kotlin, via a
  Gradle system property with a walk-up fallback) decode every file
  there — so one capture re-proves both mirrors, and both `ios.yml` and
  `android.yml` trigger on that directory.
- **Decode tolerance is explicit, per enum.** Every wire enum names a
  `TolerantEnumSerializer` (`model/JsonSupport.kt`) that maps an unknown
  or non-string value to its `UNKNOWN` member — chosen over relying on
  `coerceInputValues`, which only coerces when the PROPERTY declares a
  default, so one forgotten `= UNKNOWN` would silently reintroduce strict
  decoding. `ResultChunk.ts` goes through `EpochMillisSerializer` (numeric
  millis on WS relays, ISO string on REST rows, unparseable → 0).
  `explicitNulls = false` drops null properties on encode, so the one
  body that needs an explicit JSON null — `PATCH /sessions/:id/model`
  clearing the model — is built as a `JsonObject`
  (`UpdateSessionModelRequest.toJson()`); `RequestShapesTest` pins it.
- **Two OkHttp facts the client works around:** it refuses a body-less
  POST (archive/seen/cancel/sidecar-update send an empty body), and its
  default read timeout (10 s) is shorter than the server's 15 s fork
  hold — `forkSession` uses a dedicated client with a 30 s read timeout.
  Gzip is negotiated and inflated by OkHttp itself; never set
  `Accept-Encoding` by hand or that stops.
- **`org.json` is excluded from socket.io-client-java** in `:core`
  (`compileOnly` for the sources, `testRuntimeOnly` for the JVM tests):
  Android ships it in the platform, and leaving it on the app's runtime
  classpath fails lint's `DuplicatePlatformClasses` check.
- `ArgusJson` (`core/…/ArgusJson.kt`) is the one `Json` instance every
  wire model will decode through: `ignoreUnknownKeys`, `coerceInputValues`
  (unknown enum values → the property's `UNKNOWN` default),
  `explicitNulls = false`. `ArgusJsonTest` pins that posture. Same rule as
  iOS: never add strictness that rejects an unknown field.

## Building in CI

- **Kotlin is CI-compiled only, by decision.** The dev box gets no JDK,
  Gradle or Android SDK; `.github/workflows/android.yml` (ubuntu runner,
  `:core:build` + `:app:assembleDebug :app:lintDebug :app:testDebugUnitTest`)
  IS the compiler, exactly as `ios.yml` is for Swift. It runs on
  `workflow_dispatch`, and on push to main/dev/`feat/android-*` and on PRs
  that touch `apps/android/**`, the workflow itself, or a file outside
  `apps/android/` that its tests read or the Kotlin side mirrors:
  `packages/shared-types/src/contextWindow.ts`, `apps/web/src/lib/hotkeys.ts`,
  `packages/shared-types/fixtures/**`, and for the `:app` lockstep tests the
  vendored `apps/ios/Argus/Resources/mermaid.min.js`, `pnpm-lock.yaml` and
  `pnpm-workspace.yaml` (how those tests find the repo root). `ios.yml`
  likewise runs on `pnpm-lock.yaml`, for its mermaid lockstep test. A test
  that starts reading another file outside its app's folder needs that path
  in both of its workflow's `paths` lists, or it won't run when that file
  changes.
  **On Android a path filter isn't enough.** `gradle.properties` sets
  `org.gradle.caching=true`, and a Test task's cache key covers only what it
  declares, not files a test opens through `File()`. So a change to only
  such a file would replay a cached pass (the log says `FROM-CACHE`) without
  running the test. That's why `app/build.gradle.kts` and
  `core/build.gradle.kts` declare every repo file their tests read as task
  `inputs`. A test that reads a new one needs it added there too.
  A Kotlin change is unverified until that workflow has run on it; say so.
- **Every dependency is an exact pin** (`gradle/libs.versions.toml`, plus
  `distributionSha256Sum` on the wrapper), the fix the iOS side still owes
  itself after the floating-range CI break. `setup-gradle` validates the
  committed wrapper jar against Gradle's published checksums on every run.
- **AGP 9 gotcha: never apply `org.jetbrains.kotlin.android`.** AGP 9 has
  built-in Kotlin and errors if that plugin is applied. The catalog's
  Kotlin still reaches `:app` because `kotlin.jvm` is declared in the
  top-level `plugins {}` (`apply false`), which puts that KGP on the build
  classpath ahead of AGP's older runtime dependency. `jvmTarget` in `:app`
  follows `compileOptions.targetCompatibility`.

## Answers

- **Answer markdown renders through Markwon in an `AndroidView`**, not a
  Compose-native renderer: `AnswerSegments.split` (`:core`, over
  `MathSegments`) yields a column of Markdown / DisplayMath / Fence
  (closed ```` ```mermaid ````/```` ```html ```` only) / Image (standalone
  `![alt](path)` inside the workspace) segments, and `MarkwonMath.
  rewriteInline` folds `$x$` into Markwon's `$$x$$` inline form (outside
  fences, honouring `\$` and code spans). Streaming rule as on the web:
  an UNCLOSED renderable fence stays inside the markdown as a code block
  and snaps into a diagram when its closer arrives. GOTCHA: Markwon's
  LaTeX plugin treats `$$…$$` on one line as INLINE and `$$` on its own
  lines as a block, which is why display math is split out BEFORE
  Markwon ever sees it — feeding it a `$$\n…\n$$` block would work, but
  the inline rewrite would then have to know not to touch those lines.
- **The mermaid runtime is shared with iOS, not vendored twice.**
  `app/build.gradle.kts` adds `apps/ios/Argus/Resources` as an asset
  source dir, so `mermaid.min.js` is loaded by `assets/mermaid-android.
  html` straight out of the iOS folder; `scripts/sync-ios-mermaid.sh`
  therefore refreshes BOTH native clients, and `MermaidLockstepTest`
  (an `:app` JVM unit test) pins the bundle's `version:"x.y.z"` literal
  against the web importer's resolved version in `pnpm-lock.yaml`, same
  as the Swift test. Same posture as web/iOS: `securityLevel: 'strict'`,
  every navigation but the initial asset load cancelled, a source that
  fails to parse keeps the last good diagram (or the code block) with no
  error state.

## Keyboard and file nudges

- **Hotkeys are a third hand-mirrored table, Ctrl-only, dispatched from
  the Activity.** `Hotkeys.kt` carries the same ids/labels/scopes as
  `apps/web/src/lib/hotkeys.ts` and `apps/ios/Argus/Sources/Hotkeys.swift`
  (add a chord to all three or to none; nothing hash-pins them, though
  `android.yml` runs on edits to the TS file so a drift at least
  triggers a build). Chords are Ctrl, never Meta (the launcher key).
  The dispatch point is `MainActivity.onKeyDown`, which only sees keys
  the Compose hierarchy declined — that is what keeps a focused text
  field's editing chords intact without a per-field guard. The composer
  owns Enter/Shift+Enter/Escape via `onPreviewKeyEvent` and lets the
  VIRTUAL keyboard's Enter through as a newline (`nativeKeyEvent.
  deviceId == KeyCharacterMap.VIRTUAL_KEYBOARD`); without that check a
  soft-keyboard Enter would send. SESSION-scoped bindings reach the
  handler the open `SessionScreen` registers on `AppModel.
  sessionHotkeyHandler`, and are refused while the palette is up.
- **fs/git nudges are published as sequence-numbered batches**
  (`AppModel.fsChanges: StateFlow<FsChangeBatch>`, `gitChanges`), the
  StateFlow form of the iOS `fsChangeSeq` + `fsChanges` pair and for
  the same two reasons: the payloads carry no timestamp, so a
  `StateFlow<FSChangedPayload>` would conflate two writes to one
  directory (StateFlow drops equal values), and a burst must be ONE
  observable update. The 150 ms flush window is non-restarting. The
  file preview's own 400 ms refresh window is non-restarting too — see
  "Live file tabs" in [ios](ios.md#live-file-tabs) for why a restarting
  debounce starves.

## Push and Live Updates

- **Push is FCM with Firebase initialised at RUNTIME, and every message
  is rendered by the app.** There is no `google-services.json` and no
  google-services Gradle plugin: `AppModel.setPushEnabled` fetches
  `GET /me/push/config`, `AndroidPushBridge.initialize` builds
  `FirebaseOptions` from it (deleting and re-creating the default
  `FirebaseApp` when the identifiers changed — `initializeApp` throws on
  a second init), mints the registration token and `POST /me/devices`
  it with `platform: "android"`. The config is cached in prefs so a
  process that an incoming message starts (no login path) can
  re-initialise Firebase in `ArgusApplication.onCreate`; the manifest
  disables `firebase_messaging_auto_init_enabled`, so no token exists
  before the user opts in. `ArgusMessagingService` receives data
  messages only (see `push/` in [push](push.md) for why): `type: turn`
  becomes a `TurnNotifications` banner posted under the SESSION ID AS
  ITS TAG (a newer completion replaces the older banner — the web's
  `tag`, APNs' collapse id) unless `AppModel.isForeground` and the route
  is that session; `type: clear` cancels by tag. The same tag is what
  the socket's `session:status` handler cancels the moment `unread`
  flips false, and what `refreshAll` sweeps against the fresh unread set
  — the server's clear is best-effort (throttled in Doze, never
  delivered to a force-stopped app). The tap intent carries the session
  id as an extra with a per-session request code (extras are not part
  of `PendingIntent` identity, so one code would make every tap open
  the last session); `MainActivity` is `singleTop` and routes from
  `onCreate` (only on a fresh launch — never a recreate) and
  `onNewIntent`, via `AppModel.openSessionFromNotification`, which
  parks the id until the app is `Ready`. The toggle requests
  `POST_NOTIFICATIONS` (13+) from the gesture before registering;
  registration runs on the process scope so leaving the panel cannot
  cancel it between "token minted" and "token registered". The
  enabled flag survives logout (the token is unregistered), so the next
  login re-registers — iOS parity. Pinned at exact versions:
  `firebase-messaging` 25.1.3 and `core-ktx` 1.19.0 (NotificationCompat
  is used directly, so it is a direct pin rather than a transitive
  accident). `PushConfigDTO` is Android-only and has no Swift mirror
  by design.
- **Live Updates mirror the iOS Live Activity, over the same server
  throttle.** `push/LiveUpdates.kt` (`LiveUpdateManager`) posts one
  ongoing notification per running turn under the session id as tag
  (id 2, so it coexists with the completion banner's id 1), promoted on
  Android 16+ via `setRequestPromotedOngoing` + `ProgressStyle` +
  `setShortCriticalText` (and `POST_PROMOTED_NOTIFICATIONS` in the
  manifest), plain ongoing below. Started from the drainer's successful
  send and from `session:status` ACTIVE for the on-screen session;
  `tool` chunks advance the counters with a 2 s leading-edge throttle
  and a trailing flush (the same shape as iOS and the server — see
  "Live Activity throttles" in [push](push.md#cards-and-banners)); ended on the terminal status with a
  four-minute `setTimeoutAfter`. With push on, `start` registers the
  device token per session (`POST /me/live-activities`, `platform:
  android`) and the server's `type: live` FCM data messages drive the
  card while backgrounded; an `update` for an unknown session (the
  process was killed) starts the card from the pushed counters, which
  is why the server includes the session title. `refreshAll`
  reconciles: tracked cards whose session settled are ended, and
  ongoing cards left by a previous process are cancelled.

## Terminal

- **The terminal is the web's xterm.js in a WebView, and the vendored
  copy is version-pinned.** `ui/terminal/TerminalPane.kt` hosts
  `assets/terminal.html`, which loads `assets/xterm/{xterm.js,
  addon-fit.js, xterm.css}` — copied from the web's resolved
  `@xterm/xterm` by `scripts/sync-android-xterm.sh`, which also stamps
  `xterm/VERSION`; `XtermLockstepTest` pins that stamp to the `apps/web`
  importer in `pnpm-lock.yaml` (the minified bundle has no version
  literal to read, unlike mermaid, so the stamp is the pin — re-run the
  script, never hand-edit it). Same wire as the web `TerminalPane`:
  project-addressed open, base64 bytes both ways (output handed to
  xterm as a `Uint8Array` so ITS UTF-8 decoder stitches glyphs across
  frames; input UTF-8-encoded before base64), a seq guard against the
  duplicate a reconnect replays, output buffered until the page posts
  `ready`. The pane registers as `AppModel.activeTerminal` while
  composed (the iOS `activeTerminal`), which is how output/closed
  events reach it and how it rejoins its room on `Connected`. Leaving
  the tab tears the view down without closing the PTY (web parity).
  GOTCHA: `WebView.destroy()` wants the view detached first, so the
  controller only forgets the view in `teardown()` and destroys it from
  `AndroidView`'s `onRelease`. Unverified on a device: whether a
  hardware Ctrl+B / Ctrl+K / Ctrl+D reaches the shell while the WebView
  has focus (the page's keydown handlers should consume them before
  `MainActivity.onKeyDown` sees anything) and how well the soft
  keyboard drives xterm's hidden textarea.

## Where it stands

- **Native Android client** — Phases 0 (CI bootstrap), 1 (the `:core`
  module: DTO mirrors, REST + realtime clients, engine ports, shared
  fixtures), 2 (the app shell: login, project-grouped session list,
  streaming transcript with Markwon/mermaid/HTML/image rendering,
  composer + queue, VM cache; device-verified) and 3 (inspector, file
  and attachment previews, model picker, usage badge, attachments, fork,
  Ctrl+P/Ctrl+K palette, hotkey registry + Ctrl+/ sheet, tablet split
  layout), 4 (machine panel, account panel, creation sheets, the
  palette's on-screen entry point) and 5 (FCM push with the server's
  transport split, runtime Firebase init, the notifications toggle,
  deep link, on-screen suppression, read-sync clear and the foreground
  sweep) and 6 (the xterm.js terminal in a WebView, Live Update cards
  local + server-pushed) landed on `feat/android-native-client`. Phases
  0–4 were exercised on a device or emulator; 5 and 6 are CI-green and
  await device passes (push needs a server with `FCM_*` set; the
  terminal's hardware-key and soft-keyboard behaviour in the WebView is
  unverified). The design,
  wire contract, lockstep table, CI shape and phases are in
  `docs/plan-android-native-client.md`; the module map is at
  the top of this page. Same posture as iOS (thin client, hand-written
  decode-tolerant DTOs, ported engine, shared fixtures) with one
  deliberate constraint: **Kotlin is CI-compiled only** — the dev box
  gets no JDK/Gradle/Android SDK.
