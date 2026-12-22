import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REPO, STORE_MOD, md, runInStore } from "./test-store.js";

/**
 * A changed entry keeps the vector of every chunk whose text is byte-identical
 * to what the slot already stores: a frontmatter-only change outside the
 * embedded text (`due`) flips the hash but must not re-embed; a body change
 * re-embeds only the chunks whose text moved.
 */
const EMBED_MOD = JSON.stringify(join(REPO, "src", "embed.ts"));
const COUNT_EMBEDS = `
  const { FakeEmbedder } = await import(${EMBED_MOD});
  const embed = FakeEmbedder.prototype.embed; globalThis.__calls = 0;
  FakeEmbedder.prototype.embed = function (texts) { globalThis.__calls += texts.length; return embed.call(this, texts); };
`;

const ID = "2026-01-10-multi-chunk";
const para = (c: string) => `${c} `.repeat(150).trim(); // ~ 600+ chars: two paragraphs per chunk
const PARAS = ["alpha", "beta", "gamma", "delta"].map(para);

function write(root: string, fm: Record<string, unknown>, paras: string[]): void {
  const dir = join(root, "memory", "entries", "2026", "01");
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, `${ID}.md`),
    md({ id: ID, date: "2026-01-10", type: "todo", title: "Multi chunk", people: [], teams: [], tags: [], ...fm }, paras.join("\n\n")),
  );
}

const SYNC = `${COUNT_EMBEDS}
  const s = await import(${STORE_MOD});
  const before = globalThis.__calls;
  const r = await s.syncIndex();
  const lancedb = await import(${JSON.stringify(join(REPO, "node_modules", "@lancedb", "lancedb", "dist", "index.js"))});
  const db = await lancedb.connect(".index");
  const rows = await (await db.openTable("memory")).query().select(["rowId", "hash", "text"]).toArray();
  const hdr = await (await db.openTable("memory_headers")).query().select(["hash"]).toArray();
  console.log(JSON.stringify({ added: r.added, embedded: globalThis.__calls - before, rows: rows.map((x) => ({ rowId: x.rowId, hash: x.hash })), headerHash: hdr[0].hash }));
`;

test("sync reuses vectors for unchanged chunk text; re-embeds only moved chunks", { timeout: 240_000 }, () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "pm-reuse-")));
  const env = { MEMORY_INDEX_SLOT: "legacy", MEMORY_RANK_HEADER_LEG_WEIGHT: "1" };
  type R = { added: number; embedded: number; rows: { rowId: string; hash: string }[]; headerHash: string };
  try {
    write(root, { due: "2026-02-01" }, PARAS);
    const first = runInStore(root, SYNC, env) as R;
    assert.ok(first.rows.length >= 2, "fixture must produce a multi-chunk entry");
    assert.ok(first.embedded > 0);

    // due is not part of the embedded text: new hash, zero embedder calls.
    write(root, { due: "2026-03-01" }, PARAS);
    const second = runInStore(root, SYNC, env) as R;
    assert.equal(second.added, 1);
    assert.equal(second.embedded, 0);
    assert.notEqual(second.rows[0]!.hash, first.rows[0]!.hash);
    assert.equal(second.rows.length, first.rows.length);
    assert.notEqual(second.headerHash, first.headerHash);

    // Body change in the last paragraph: only the chunk(s) holding it are embedded.
    write(root, { due: "2026-03-01" }, [...PARAS.slice(0, -1), para("omega")]);
    const third = runInStore(root, SYNC, env) as R;
    assert.equal(third.added, 1);
    // Header text carries no body, so it is reused too: only the moved chunk is embedded.
    assert.equal(third.embedded, 1);
    assert.ok(third.rows.length >= 2);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
