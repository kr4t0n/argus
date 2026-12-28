# Verifying a change

A pull request into `dev` gets the two `ci.yml` jobs, plus `ios.yml` or
`android.yml` when it touches their paths. [AGENTS.md](../AGENTS.md), "Local
development", lists those commands. This page covers what they don't show.
Run the parts your change touches, on your branch and on its base, and
compare.

| Your change touches | Check |
| --- | --- |
| a `package.json` or a lockfile | [Lockfile](#lockfile), [Dependency bumps](#dependency-bumps) |
| `site/` | [The site](#the-site) |
| `helm/` | [The Helm chart](#the-helm-chart) |
| `deploy/`, `.dockerignore` | [Container images](#container-images) |
| `apps/web` | [The web app without a backend](#the-web-app-without-a-backend) |
| `apps/server` | [The server without a database](#the-server-without-a-database) |
| a file with a copy elsewhere | [Files that change together](#files-that-change-together) |

The commands are for bash, from the repo root, in a clone set up with:

```bash
pnpm install --frozen-lockfile
pnpm --filter @argus/server exec prisma generate
```

## Lockfile

`ci.yml` installs with `--no-frozen-lockfile`, so a `package.json` edit
without its lockfile change still goes green. Both Dockerfiles install with
`--frozen-lockfile`, so the image build is where it would fail.

```bash
pnpm install --frozen-lockfile --lockfile-only
```

This exits 1 on a stale lockfile and names the packages that don't match.
`site/` is outside the pnpm workspace and has an npm lockfile of its own.
`npm ci` there fails only when a locked version is outside the range in
`package.json`.

## The site

No workflow builds `site/` on a pull request. `pages-publish.yml` builds and
publishes it once a change reaches `main`.

```bash
(cd site && npm ci && ASTRO_BASE=/argus/ npm run build)
```

The pages land in `site/dist/`. `ASTRO_BASE` is the path GitHub Pages serves
them under.

## The Helm chart

No workflow renders `helm/` on a pull request. `helm-publish.yml` packages it
once a change reaches `main`, and names the Helm version to use. The chart's
defaults don't render (`auth.jwtSecret is required`), so give it
placeholders. This set turns on every optional block:

```bash
t=$(mktemp -d)
cat > "$t/all.yaml" <<'YAML'
auth: { jwtSecret: placeholder, adminPassword: placeholder }
externalDatabase: { url: postgresql://db/argus }
externalRedis: { url: redis://redis:6379 }
objectStore: { endpoint: http://minio:9000, accessKey: placeholder, secretKey: placeholder }
apns: { teamId: placeholder, keyId: placeholder, keyBase64: placeholder }
fcm: { serviceAccountBase64: placeholder, projectId: placeholder, appId: placeholder, apiKey: placeholder, senderId: placeholder }
imagePullSecrets: [{ name: placeholder }]
ingress: { enabled: true, server: { host: api.example.com } }
YAML
git archive origin/dev helm | tar -x -C "$t"
for values in "$t/all.yaml" helm/argus/examples/values.tailscale.yaml; do
  helm lint --strict helm/argus -f "$values"
  diff <(helm template argus "$t/helm/argus" -f "$values") <(helm template argus helm/argus -f "$values")
done
```

The diff is what your change does to the manifests. `helm lint --strict` alone
isn't enough: it exits 0 on the defaults, which can't render.

## Container images

`docker-publish.yml` builds the images only for pull requests into `main`, so
a Dockerfile change reaches `dev` unbuilt.

```bash
docker build -f deploy/server.Dockerfile -t argus-server .
docker build -f deploy/web.Dockerfile -t argus-web .
```

## The web app without a backend

There are no web tests, so a change to `apps/web` is checked in a browser.
With Docker, use the real stack (AGENTS.md, "Local development"). Without it,
this script signs in through the form and opens every route, with the API
answered from the captured responses in `packages/shared-types/fixtures/`.
It needs a folder outside the repo, with a browser:

```bash
t=$(mktemp -d) && echo "$t"
npm install --prefix "$t" playwright-core@1.63.0
"$t/node_modules/.bin/playwright-core" install --only-shell chromium
```

Save this as `$t/web-pass.mjs`:

```js
import { readFileSync } from 'node:fs';
import { chromium } from 'playwright-core';

const [base, shots] = process.argv.slice(2);
const load = (name) =>
  JSON.parse(readFileSync(`packages/shared-types/fixtures/${name}.json`, 'utf8'));

const login = load('login');
const machine = { ...load('machines')[0], status: 'online' };
const [project] = load('projects');
const detail = load('session-detail');
// The captured sessions predate these two fields; without them the
// sidebar has no project to list them under.
const pin = (s) => ({ ...s, projectId: project.id, cliType: 'codex' });
detail.session = pin(detail.session);
const { id } = detail.session;

const days = Array.from({ length: 365 }, (_, i) => ({
  date: new Date(Date.now() - (364 - i) * 864e5).toISOString().slice(0, 10),
  count: i % 5,
}));

const answers = {
  '/auth/login': login,
  '/auth/me': { user: login.user },
  '/auth/api-keys': [],
  '/machines': [machine],
  [`/machines/${machine.id}/sidecar/version`]: {},
  [`/machines/${machine.id}/models`]: load('model-catalog'),
  '/projects': [project],
  '/projects/removed': [],
  [`/projects/${project.id}/fs/list`]: load('fs-list'),
  [`/projects/${project.id}/git/log`]: load('git-log'),
  '/sessions': load('sessions').map(pin),
  [`/sessions/${id}`]: detail,
  [`/sessions/${id}/seen`]: detail.session,
  [`/sessions/${id}/chunks`]: { commands: [], chunks: [] },
  '/me/activity': { days },
  '/me/extensions': load('me-extensions'),
  '/me/quota': load('me-quota'),
  '/me/rules': { rules: '' },
  '/me/usage': load('me-usage'),
};

const problems = [];
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
page.on('pageerror', (e) => problems.push(`page error: ${e.message}`));
page.on('console', (m) => {
  // `Warning:` is React's development build talking, on the dev server only.
  if (m.type() === 'error' && !m.text().startsWith('Warning:')) problems.push(`console: ${m.text()}`);
});

// The app calls port 4000 on whatever host served the page.
const api = `http://${new URL(base).hostname}:4000`;
await page.route(`${api}/**`, (route) => {
  const { pathname } = new URL(route.request().url());
  if (pathname in answers) return route.fulfill({ json: answers[pathname] });
  problems.push(`no mock: ${route.request().method()} ${pathname}`);
  return route.fulfill({ status: 404, json: { message: 'no mock' } });
});
// Socket.IO's handshake: enough for the app to count as connected.
await page.routeWebSocket(/:4000\/socket\.io\//, (ws) => {
  ws.onMessage((m) => String(m).startsWith('40/stream,') && ws.send('40/stream,{"sid":"mock"}'));
  ws.send('0{"sid":"mock","upgrades":[],"pingInterval":25000,"pingTimeout":20000}');
});

const show = async (name) => {
  await page.waitForLoadState('networkidle');
  await page.screenshot({ path: `${shots}/${name}.png` });
  const text = (await page.locator('#root').innerText()).replace(/\s+/g, ' ');
  if (!text) problems.push(`${name}: blank page`);
  console.log(`${name}  ${new URL(page.url()).pathname}  ${text.length} characters`);
};

await page.goto(`${base}/`);
await page.waitForURL('**/login');
await show('login');
await page.fill('[name=email]', login.user.email);
await page.fill('[name=password]', 'placeholder');
await page.click('[type=submit]');
await page.waitForURL(`${base}/`);
await show('home');
for (const [name, path] of [
  ['session', `/sessions/${id}`],
  ['machine', `/machines/${machine.id}`],
  ['user', '/user'],
]) {
  await page.goto(base + path);
  await show(name);
}
await browser.close();
console.log(problems.length ? problems.join('\n') : 'no problems');
process.exitCode = problems.length ? 1 : 0;
```

Build the app and serve it:

```bash
pnpm build
pnpm --filter @argus/web exec vite preview --host 127.0.0.1 --port 4173 --strictPort
```

Then, in a second terminal with the same `$t`:

```bash
node "$t/web-pass.mjs" http://127.0.0.1:4173 "$t"
```

It writes one screenshot per route and exits 1 on a blank page, a page or
console error, or a request it has no answer for. Add the answers your change
needs. Live updates, sending a turn and the terminal stay untested.

A Vite, plugin or Tailwind change can break the dev server and leave the build
fine, so run the script against that too. `vite.config.ts` opens the dev
server to the network, and `--host 127.0.0.1` keeps it on your machine:

```bash
pnpm --filter @argus/web exec vite --host 127.0.0.1 --port 5173 --strictPort
```

Then type an email on `/login` and edit a string in
`apps/web/src/pages/Login.tsx`. The page should show the edit and keep what
you typed.

## The server without a database

There are no server tests either. With Docker, run the real stack. Without
it, this shows that every module, every route and the Prisma engine load:

```bash
pnpm build
(cd apps/server && DATABASE_URL=postgresql://127.0.0.1:1/argus REDIS_URL=redis://127.0.0.1:1 \
  JWT_SECRET=placeholder ADMIN_EMAIL=admin@argus.local ADMIN_PASSWORD=placeholder \
  node dist/main.js)
```

It should map the routes and then exit 1 at its first query, with
`Can't reach database server`. It says nothing about how a route behaves or
whether a migration applies.

## Dependency bumps

How to bump one package without moving others, and which ones are held back,
is in AGENTS.md under "Nest 10 pins its dependencies exactly".

`pnpm audit`, and `npm audit` in `site/`, read the lockfiles, so they also
list packages that never ship. The server image carries what this puts in the
folder, by the same step `deploy/server.Dockerfile` runs:

```bash
t=$(mktemp -d)
pnpm --filter @argus/server deploy --prod --legacy "$t/server"
ls "$t/server/node_modules/.pnpm"
```

The web image carries only the packages Vite bundled:

```bash
(cd apps/web && node --input-type=module -e '
import { build } from "vite";
const list = (_, bundle) => {
  const shipped = Object.values(bundle).flatMap((chunk) => Object.entries(chunk.modules ?? {}));
  const names = shipped.filter(([, m]) => m.renderedLength > 0).map(([id]) => id.match(/\.pnpm\/([^/]+)/)?.[1]);
  console.log([...new Set(names)].filter(Boolean).sort().join("\n"));
};
await build({ logLevel: "error", build: { write: false }, plugins: [{ name: "list", generateBundle: list }] });
')
```

### The upload route

Nest 10 turns multer's errors into responses by their message, so a multer
bump can change the answers of `POST /attachments` without failing the build.
This runs the built controller, guard, service and S3 client over HTTP, with
only the database, the API keys and the object store stubbed. Save it as
`$t/upload-pass.cjs`, in a folder outside the repo:

```js
process.env.ATTACHMENT_MAX_FILE_BYTES = '1024'; // read when the controller loads
const http = require('node:http');
const path = require('node:path');
const server = path.resolve('apps/server');
const need = require('node:module').createRequire(`${server}/package.json`);
const built = (file) => need(`${server}/dist/${file}`);

need('reflect-metadata');
const { Module, ValidationPipe } = need('@nestjs/common');
const { ConfigService } = need('@nestjs/config');
const { HttpAdapterHost, NestFactory } = need('@nestjs/core');
const { JwtModule } = need('@nestjs/jwt');
const { S3Client } = need('@aws-sdk/client-s3');
const { AllExceptionsFilter } = built('common/all-exceptions.filter');
const { PrismaService } = built('infra/prisma/prisma.service');
const { AttachmentController } = built('modules/attachment/attachment.controller');
const { AttachmentService } = built('modules/attachment/attachment.service');
const { S3_CLIENT } = built('modules/attachment/s3.provider');
const { ApiKeyService } = built('modules/auth/api-key.service');

const listen = (s) =>
  new Promise((done) => s.listen(0, '127.0.0.1', () => done(`http://127.0.0.1:${s.address().port}`)));

(async () => {
  // An object store that keeps PUT bodies by path and accepts any signature.
  const objects = new Map();
  const store = http.createServer((req, res) => {
    const parts = [];
    req.on('data', (d) => parts.push(d)).on('end', () => {
      if (req.method === 'PUT') objects.set(req.url.split('?')[0], Buffer.concat(parts));
      res.end(req.method === 'GET' ? objects.get(req.url.split('?')[0]) : undefined);
    });
  });
  const endpoint = await listen(store);

  const rows = new Map();
  const attachment = {
    create: async ({ data }) => {
      const row = { ...data, id: `a${rows.size + 1}`, createdAt: new Date() };
      rows.set(row.id, row);
      return row;
    },
    findUnique: async ({ where }) => rows.get(where.id) ?? null,
  };
  const user = { id: 'u1', email: 'admin@argus.local', role: 'admin' };
  const s3 = new S3Client({
    endpoint,
    region: 'us-east-1',
    forcePathStyle: true,
    credentials: { accessKeyId: 'placeholder', secretAccessKey: 'placeholder' },
  });

  class Probe {}
  Module({
    imports: [JwtModule.register({ secret: 'placeholder' })],
    controllers: [AttachmentController],
    providers: [
      AttachmentService,
      { provide: PrismaService, useValue: { attachment } },
      { provide: ConfigService, useValue: new ConfigService() },
      { provide: S3_CLIENT, useValue: s3 },
      {
        provide: ApiKeyService,
        useValue: { verify: async (key) => ({ id: key, readonly: key === 'reader', user }) },
      },
    ],
  })(Probe);

  // The same global setup as src/main.ts.
  const app = await NestFactory.create(Probe, { logger: ['error'] });
  app.use(need('compression')());
  app.useGlobalPipes(new ValidationPipe({ transform: true, whitelist: true }));
  app.useGlobalFilters(new AllExceptionsFilter(app.get(HttpAdapterHost).httpAdapter));
  await app.listen(0, '127.0.0.1');
  const url = `http://127.0.0.1:${app.getHttpServer().address().port}`;

  const post = async (label, field, bytes, key = 'writer') => {
    const body = new FormData();
    if (field) body.append(field, new Blob([bytes], { type: 'text/plain' }), '名前.txt');
    else body.append('note', 'no file here');
    const res = await fetch(`${url}/attachments`, {
      method: 'POST',
      headers: { 'X-API-Key': key },
      body,
    });
    const json = await res.json();
    console.log(`${label}: ${res.status} ${json.message ?? json.filename}`);
    return json;
  };

  const sent = await post('upload', 'file', 'hello');
  const res = await fetch(url + sent.url);
  console.log(`download: ${res.status} ${await res.text()} ${res.headers.get('content-disposition')}`);
  console.log(`bad token: ${(await fetch(`${url}/attachments/${sent.id}?t=x`)).status}`);
  await post('stray field', 'other', 'hello');
  await post('no file', null);
  await post('too large', 'file', 'x'.repeat(2048));
  await post('read-only key', 'file', 'hello', 'reader');

  await app.close();
  store.close();
  store.closeAllConnections();
  s3.destroy();
})();
```

```bash
pnpm build
node "$t/upload-pass.cjs"
```

It should print:

```text
upload: 201 名前.txt
download: 200 hello inline; filename="__.txt"; filename*=UTF-8''%E5%90%8D%E5%89%8D.txt
bad token: 401
stray field: 400 Unexpected field
no file: 400 no file provided (form field "file")
too large: 413 File too large
read-only key: 403 read-only API key
```

## Files that change together

"Nothing" means a missed copy goes green.

| When you change | Also change | A miss is caught by |
| --- | --- | --- |
| `packages/shared-types/src/protocol.ts` | `packages/sidecar/internal/protocol/protocol.go`, limits such as `streamMaxLen` and `FS_READ_MAX_BYTES` included | nothing |
| a DTO or event in `packages/shared-types/src/{api,protocol,ws}.ts` | ArgusKit's `Models/` and `Realtime/StreamClient.swift`; Android `:core`'s `model/` and `realtime/StreamClient.kt`; the fixtures, with `scripts/capture-client-fixtures.sh` | both clients' fixture tests, once the fixtures are captured again |
| `packages/shared-types/src/contextWindow.ts` | `ContextWindow.swift`, `ContextWindow.kt`, and the hash in both lockstep tests | `ContextWindowLockstepTests` (iOS), `ContextWindowLockstepTest` (Android) |
| `packages/shared-types/src/usage.ts` | `UsageMath.swift`, `UsageMath.kt`; a data migration if `parseUsage` returns something else, since `Command.usage` is stored | nothing |
| `SEARCH_HL_START` / `SEARCH_HL_STOP` in `packages/shared-types/src/api.ts` | `HL_START` / `HL_STOP` in the server's `search.service.ts`, `SearchSnippet.swift`, `SearchSnippet.kt` | nothing |
| `apps/web/src/lib/deltaSplit.ts` | `DeltaSplit.swift`, `DeltaSplit.kt`, `answerPreview` in the server's `push.service.ts` | nothing |
| `apps/web/src/lib/hotkeys.ts` | `Hotkeys.swift`, `Hotkeys.kt` | nothing |
| `apps/web/src/lib/sessionMatch.ts` | `SessionMatch.swift`, `SessionMatch.kt` | nothing |
| `sortProjectGroups` in `apps/web/src/lib/projects.ts` | `projectGroups` in iOS's `Stores.swift`, `ProjectGroups.kt` | nothing |
| the math delimiter rules in `apps/web/src/lib/markdown.ts` | `MathDelimiters`, `MathSegments` and `InlineMath` in both clients | nothing |
| the path helpers in `apps/web/src/components/FileChips.tsx`, or the image `src` split in `StreamViewer.tsx` | `FileReferences.swift`, `FileReferences.kt` | nothing |
| `isDedicatedPanelTool` in `apps/web/src/components/ActivityPill.tsx` | `TodoWindow.tsx`, `SubAgentWindow.tsx`, `DedicatedPanels.swift`, `DedicatedPanels.kt` | nothing |
| the live-turn keys in the server's `push.service.ts` | `ContentState` in `TurnActivityAttributes.swift`, `ArgusMessagingService.kt` | nothing |
| `applyThemeImmediate` in `apps/web/src/lib/theme.ts` | the inline script in `apps/web/index.html` | nothing |
| mermaid in `pnpm-lock.yaml` | `apps/ios/Argus/Resources/mermaid.min.js`, which Android loads too, with `scripts/sync-ios-mermaid.sh` | `MermaidLockstepTests` (iOS), `MermaidLockstepTest` (Android) |
| `@xterm/xterm` in `pnpm-lock.yaml` | `apps/android/app/src/main/assets/xterm/`, with `scripts/sync-android-xterm.sh` | `XtermLockstepTest` (Android) |
| `katex` in `apps/web` | stay on the minor that `rehype-katex` resolves | nothing |
| `schema.prisma` | a migration, the `toDto` mapper, and the `INSERT` in `SessionService.fork` for a `Command` or `ResultChunk` column a fork should carry | nothing |
| the pnpm version | `packageManager` in the root and `apps/server` manifests, both Dockerfiles | nothing |
| the Node major | `.nvmrc`, `engines` in the root manifest, both Dockerfiles, `ci.yml`, `pages-publish.yml` | nothing |
| the Go version | `ci.yml`, `argus-sidecar-release.yml`, and the macOS floor in `INSTALLATION.md` | nothing |
| which files outside its app a native test reads | both `paths` lists in `ios.yml` or `android.yml`, and on Android the task `inputs` in that module's `build.gradle.kts` | nothing |
