// Runs both copies of mermaid argus ships: the npm build the web bundles,
// and the vendored file the iOS and Android apps load. Node has no DOM, so
// this parses diagrams and never draws one; kanban needs a DOM to parse.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { test } from 'node:test';
import vm from 'node:vm';
import web from 'mermaid';

const vendored = readFileSync(
  new URL('../../ios/Argus/Resources/mermaid.min.js', import.meta.url),
  'utf8',
);
vm.runInThisContext(vendored);
const copies = { web, vendored: globalThis.mermaid };

const plain = {
  frontmatter: '---\ntitle: Deploy\nconfig:\n  flowchart:\n    nodeSpacing: 40\n---\nflowchart LR\n  A --> B',
  'flowchart node': 'flowchart LR\n  A@{ shape: circle, label: Start } --> B',
  'sequence participant': 'sequenceDiagram\n  participant A@{ "type": "database" }\n  A->>B: read',
};
const aliased = {
  frontmatter: '---\ntitle: &name Deploy\nconfig:\n  look: *name\n---\nflowchart LR\n  A --> B',
  'flowchart node': 'flowchart LR\n  A@{ shape: &name circle, label: *name } --> B',
  'sequence participant': 'sequenceDiagram\n  participant A@{ "type": &name "database", "alias": *name }\n  A->>B: read',
};

for (const [copy, mermaid] of Object.entries(copies)) {
  for (const [where, src] of Object.entries(plain)) {
    test(`${copy}: plain YAML in a ${where} parses`, async () => {
      assert.ok(await mermaid.parse(src, { suppressErrors: true }));
    });
  }
  for (const [where, src] of Object.entries(aliased)) {
    test(`${copy}: a YAML alias in a ${where} is refused`, async () => {
      await assert.rejects(mermaid.parse(src), /aliases are not supported/);
      assert.equal(await mermaid.parse(src, { suppressErrors: true }), false);
    });
  }
}

test('the vendored file is the installed mermaid.min.js', () => {
  const installed = createRequire(import.meta.url).resolve('mermaid/dist/mermaid.min.js');
  assert.ok(vendored === readFileSync(installed, 'utf8'), 'run scripts/sync-ios-mermaid.sh');
});
