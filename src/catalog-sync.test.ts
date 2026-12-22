import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import * as lancedb from "@lancedb/lancedb";
import { hashEntry } from "./ingest.js";
import { LegacyCatalog, metaOf } from "./catalog.js";
import { buildChainIndex } from "./chains.js";
import { CATALOG_VERSION } from "./index-slots.js";
import { LanceCatalog } from "./catalog-lance.js";
import type { Store } from "./graphs.js";
import type { MemoryEntry } from "./schema.js";
import {
  catalogOutdated,
  dropCatalogTables,
  ensureCatalogIndices,
  entryRowFor,
  manifestFor,
  metaFromRow,
  openCatalogTables,
  readManifest,
  scanDirMtimes,
  syncCatalogTables,
  writeManifest,
} from "./catalog-sync.js";

/**
 * Unit coverage for the catalog's write side — the incremental rules
 * (`syncCatalogTables`), the row ⇄ meta round trip, the manifest, and the
 * build-from-disk path `LanceCatalog.refresh()` takes. The shadow test only
 * ever builds once; everything here is the second build onwards.
 */

function storeDirOf(root: string, graph: string): string {
  return graph === "default" ? join(root, "memory") : join(root, "memory-graphs", graph);
}

function storeOf(root: string, graph: string): Store {
  const dir = storeDirOf(root, graph);
  return { graph, dir, entriesDir: join(dir, "entries"), summariesDir: join(dir, "summaries"), manifestPath: join(dir, "GRAPH.md") };
}

interface EntrySpec {
  id: string;
  date?: string;
  type?: MemoryEntry["type"];
  title?: string;
  body?: string;
  tags?: string[];
  follows?: string[];
  closes?: string[];
  drops?: string[];
  replaces?: string[];
  blocked_by?: string[];
  parent?: string;
  /** Ids of the entries a `summary` compacts — the other half of `referrers`. */
  sources?: string[];
  updated?: string;
  graphs?: string[];
}

/** Materialize the Markdown of every membership and return the logical entry. */
function makeEntry(root: string, p: EntrySpec): MemoryEntry {
  const date = p.date ?? "2026-01-01";
  const type = p.type ?? "note";
  const title = p.title ?? `title of ${p.id}`;
  const body = p.body ?? `body of ${p.id}`;
  const tags = p.tags ?? [];
  const graphs = p.graphs ?? ["default"];
  const [y, m] = date.split("-");
  const fm = [
    "---",
    `id: ${p.id}`,
    `date: ${date}`,
    `type: ${type}`,
    `title: ${JSON.stringify(title)}`,
    ...(tags.length ? ["tags:", ...tags.map((t) => `  - ${t}`)] : []),
    ...(p.follows?.length ? ["follows:", ...p.follows.map((f) => `  - ${f}`)] : []),
    ...(["closes", "drops", "replaces"] as const).flatMap((k) => (p[k]?.length ? [`${k}:`, ...p[k]!.map((f) => `  - ${f}`)] : [])),
    ...(p.blocked_by?.length ? ["blocked_by:", ...p.blocked_by.map((s) => `  - ${s}`)] : []),
    ...(p.parent ? [`parent: ${p.parent}`] : []),
    ...(p.sources?.length ? ["sources:", ...p.sources.map((s) => `  - ${s}`)] : []),
    ...(p.updated ? [`updated: ${p.updated}`] : []),
    "---",
  ].join("\n");
  const paths: Record<string, string> = {};
  for (const g of graphs) {
    const dir = join(storeDirOf(root, g), "entries", y!, m!);
    mkdirSync(dir, { recursive: true });
    const path = join(dir, `${p.id}.md`);
    writeFileSync(path, `${fm}\n\n${body}\n`, "utf8");
    paths[g] = path;
  }
  return {
    id: p.id,
    date,
    type,
    title,
    people: [],
    teams: [],
    tags,
    ...(p.sources?.length ? { sources: p.sources } : {}),
    ...(p.follows?.length ? { follows: p.follows } : {}),
    ...(p.closes?.length ? { closes: p.closes } : {}),
    ...(p.drops?.length ? { drops: p.drops } : {}),
    ...(p.replaces?.length ? { replaces: p.replaces } : {}),
    ...(p.blocked_by?.length ? { blocked_by: p.blocked_by } : {}),
    ...(p.parent ? { parent: p.parent } : {}),
    ...(p.updated ? { updated: p.updated } : {}),
    body,
    path: paths[graphs[0]!]!,
    paths,
    graphs,
  };
}

async function entryIds(db: lancedb.Connection): Promise<string[]> {
  const { entries } = await openCatalogTables(db);
  if (!entries) return [];
  const rows = (await entries.query().select(["id"]).toArray()) as { id: string }[];
  return rows.map((r) => r.id).sort();
}

async function fileRelpaths(db: lancedb.Connection): Promise<string[]> {
  const { files } = await openCatalogTables(db);
  if (!files) return [];
  const rows = (await files.query().select(["relpath"]).toArray()) as { relpath: string }[];
  return rows.map((r) => r.relpath).sort();
}

function tempRoot(prefix: string): string {
  return realpathSync(mkdtempSync(join(tmpdir(), prefix)));
}

test("syncCatalogTables: first build, idempotent re-sync, content change, membership change, deletion", async () => {
  const root = tempRoot("pm-catsync-");
  try {
    const db = await lancedb.connect(join(root, ".index", "slots", "next"));
    const a = makeEntry(root, { id: "2026-01-01-a" });
    const b = makeEntry(root, { id: "2026-02-01-b", date: "2026-02-01", type: "decision" });

    assert.deepEqual(await syncCatalogTables(db, [a, b], { root }), { added: 2, removed: 0, unchanged: 0 }, "first build adds every entry");
    assert.deepEqual(await entryIds(db), ["2026-01-01-a", "2026-02-01-b"]);
    assert.deepEqual(await fileRelpaths(db), [relative(root, a.path), relative(root, b.path)].sort());

    assert.deepEqual(await syncCatalogTables(db, [a, b], { root }), { added: 0, removed: 0, unchanged: 2 }, "an unchanged corpus rewrites nothing");

    // content change: same id, new hash → exactly one row replaced
    const a2 = makeEntry(root, { id: "2026-01-01-a", body: "rewritten body" });
    assert.notEqual(hashEntry(a2), hashEntry(a), "the fixture really changed");
    assert.deepEqual(await syncCatalogTables(db, [a2, b], { root }), { added: 1, removed: 0, unchanged: 1 });
    assert.deepEqual(await entryIds(db), ["2026-01-01-a", "2026-02-01-b"], "a replaced entry is not duplicated");
    const { entries: table } = await openCatalogTables(db);
    const rows = (await table!.query().select(["id", "hash"]).where("id = '2026-01-01-a'").toArray()) as { id: string; hash: string }[];
    assert.equal(rows.length, 1, "one row per entry after a replace");
    assert.equal(rows[0]!.hash, hashEntry(a2), "the row carries the new hash");

    // membership change only: the hash is unchanged, the row must still be replaced
    const b2 = makeEntry(root, { id: "2026-02-01-b", date: "2026-02-01", type: "decision", graphs: ["default", "team-x"] });
    assert.equal(hashEntry(b2), hashEntry(b), "copying between graphs never changes the content hash");
    assert.deepEqual(await syncCatalogTables(db, [a2, b2], { root }), { added: 1, removed: 0, unchanged: 1 }, "a membership change replaces the row");
    assert.deepEqual(await fileRelpaths(db), [relative(root, a2.path), ...Object.values(b2.paths).map((p) => relative(root, p))].sort(), "one file row per materialization");

    assert.deepEqual(await syncCatalogTables(db, [a2], { root }), { added: 0, removed: 1, unchanged: 1 }, "a dropped entry is removed");
    assert.deepEqual(await entryIds(db), ["2026-01-01-a"]);
    assert.deepEqual(await fileRelpaths(db), [relative(root, a2.path)], "its file rows go with it");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("entryRowFor/metaFromRow round-trip to the same meta LegacyCatalog would emit", () => {
  const root = tempRoot("pm-catrow-");
  try {
    for (const spec of [
      { id: "2026-01-01-plain" },
      { id: "2026-03-01-rich", date: "2026-03-01", type: "decision" as const, tags: ["budget", "k8s"], follows: ["2026-01-01-plain"], updated: "2026-04-01", graphs: ["default", "team-x"] },
      { id: "2026-05-01-rollup", date: "2026-05-01", type: "summary" as const, sources: ["2026-01-01-plain", "2026-03-01-rich"] },
      { id: "2026-06-01-outcome", date: "2026-06-01", follows: ["2026-01-01-plain", "2026-03-01-rich"], closes: ["2026-01-01-plain"], drops: ["2026-03-01-rich"], replaces: ["2026-01-01-plain"] },
      { id: "2026-07-01-tasks", date: "2026-07-01", type: "todo" as const, blocked_by: ["2026-01-01-plain", "2026-03-01-rich"], parent: "2026-06-01-outcome" },
    ]) {
      const e = makeEntry(root, spec);
      const { lex: _lex, ...row } = entryRowFor(e, root);
      assert.deepEqual(metaFromRow(row, root), metaOf(e), spec.id);
    }
    const e = makeEntry(root, { id: "2026-01-01-plain" });
    const row = entryRowFor(e, root);
    assert.equal(row.updated, "", "an unset updated is stored as the empty string");
    assert.equal(row.home_path, relative(root, e.path), "paths are stored relative to the root");
    assert.ok(row.len > 0 && row.lex.split(" ").length === row.len, "len is the token count of lex");
    assert.ok(row.chunks >= 1, "every entry has at least one chunk");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("metaFromRow rejects a row whose type is outside the schema enum", () => {
  const root = tempRoot("pm-catrow-bad-");
  try {
    const { lex: _lex, ...row } = entryRowFor(makeEntry(root, { id: "2026-01-01-plain" }), root);
    assert.throws(
      () => metaFromRow({ ...row, type: "nonsense" }, root),
      /entry '2026-01-01-plain' has unknown type 'nonsense'/,
      "a corrupt type column names the offending entry",
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("manifest: round-trip, generation increments, N/avgdl read from the entries table", async () => {
  const root = tempRoot("pm-catman-");
  try {
    const dir = join(root, ".index", "slots", "next");
    const db = await lancedb.connect(dir);
    assert.equal(await readManifest(dir), null, "no manifest before the first write");

    const entries = [makeEntry(root, { id: "2026-01-01-a" }), makeEntry(root, { id: "2026-02-01-b", date: "2026-02-01" })];
    await syncCatalogTables(db, entries, { root });
    const dirs = await scanDirMtimes([storeOf(root, "default")], root);
    assert.ok(Object.keys(dirs).includes(join("memory", "entries")), `entries dir is tracked: ${Object.keys(dirs).join(", ")}`);
    assert.ok(Object.keys(dirs).includes(join("memory", "entries", "2026", "01")), "per-month dirs are tracked");

    const first = await manifestFor(db, dirs, null);
    assert.equal(first.generation, 1);
    assert.equal(first.N, 2);
    const expectedAvgdl = entries.reduce((s, e) => s + entryRowFor(e, root).len, 0) / 2;
    assert.equal(first.avgdl, expectedAvgdl, "avgdl is the mean token count");
    await writeManifest(dir, first);
    assert.deepEqual(await readManifest(dir), first, "the manifest round-trips through zod");

    const second = await manifestFor(db, dirs, await readManifest(dir));
    assert.equal(second.generation, 2, "generation advances from the previous manifest");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("dropCatalogTables removes both tables and is a no-op on an empty connection", async () => {
  const root = tempRoot("pm-catdrop-");
  try {
    const db = await lancedb.connect(join(root, ".index", "slots", "next"));
    await dropCatalogTables(db); // nothing to drop
    await syncCatalogTables(db, [makeEntry(root, { id: "2026-01-01-a" })], { root });
    assert.deepEqual((await db.tableNames()).sort(), ["entries", "files"]);
    await dropCatalogTables(db);
    assert.deepEqual(await db.tableNames(), []);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("LanceCatalog.open with autoRefresh builds the catalog from the Markdown on disk", async () => {
  const root = tempRoot("pm-catrefresh-");
  try {
    const dir = join(root, ".index", "slots", "next");
    const stores = [storeOf(root, "default")];
    makeEntry(root, { id: "2026-01-01-a", tags: ["budget"] });
    makeEntry(root, { id: "2026-02-01-b", date: "2026-02-01", type: "decision", follows: ["2026-01-01-a"] });
    // reaches its target through `sources` only — the other arm of referrers' predicate
    makeEntry(root, { id: "2026-03-01-rollup", date: "2026-03-01", type: "summary", sources: ["2026-01-01-a"] });

    const catalog = await LanceCatalog.open({ slot: "next", dir, root, stores, mode: "postings" });
    assert.equal(catalog.kind, "lance");
    assert.equal(catalog.format, 2);
    assert.equal(await catalog.count(), 3, "every entry was ingested from disk");
    assert.deepEqual((await catalog.filter({ tag: "budget" })).map((m) => m.id), ["2026-01-01-a"]);
    assert.deepEqual(
      (await catalog.referrers("2026-01-01-a")).map((m) => m.id).sort(),
      ["2026-02-01-b", "2026-03-01-rollup"],
      "referrers matches through follows AND through sources",
    );
    assert.deepEqual((await catalog.referrers("2026-02-01-b")).map((m) => m.id), [], "no one refers to the decision");
    const rollup = (await catalog.byIds(["2026-03-01-rollup"]))[0]!;
    assert.deepEqual(rollup.sources, ["2026-01-01-a"], "sources survive the row round-trip");
    assert.ok(!("follows" in rollup), "an entry with no follows carries no follows key");
    assert.deepEqual((await catalog.linked()).map((m) => m.id).sort(), ["2026-01-01-a", "2026-02-01-b"], "a sources-only entry is not a chain member");
    assert.ok((await catalog.lexical("budget", new Set(["2026-01-01-a"]), 10)).length > 0, "the lexical leg scores the rebuilt index");

    const manifest = await readManifest(dir);
    assert.equal(manifest?.N, 3, "refresh wrote a manifest");
    assert.deepEqual(await catalog.refresh(), { refreshed: false }, "an existing table is not rebuilt");

    // the indices survive a reopen and the FTS leg answers from them
    await ensureCatalogIndices(await lancedb.connect(dir));
    const reopened = await LanceCatalog.open({ slot: "next", dir, root, stores, mode: "fts", autoRefresh: false });
    assert.deepEqual((await reopened.lexical("budget", new Set(["2026-01-01-a"]), 10)).map((h) => h.id), ["2026-01-01-a"]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("LanceCatalog: explicit link fields reach linked() and referrers(), so chain status matches the legacy reading", async () => {
  const root = tempRoot("pm-catlinks-");
  try {
    const dir = join(root, ".index", "slots", "next");
    const stores = [storeOf(root, "default")];
    makeEntry(root, { id: "2026-01-01-todo", type: "todo" });
    makeEntry(root, { id: "2026-01-02-todo-b", date: "2026-01-02", type: "todo" });
    makeEntry(root, { id: "2026-01-05-done", date: "2026-01-05", follows: ["2026-01-01-todo"], closes: ["2026-01-01-todo"] });
    // a hand edit: the explicit field without the matching follows still links
    makeEntry(root, { id: "2026-01-06-dropped", date: "2026-01-06", drops: ["2026-01-02-todo-b"] });

    const catalog = await LanceCatalog.open({ slot: "next", dir, root, stores, mode: "postings" });
    const linked = await catalog.linked();
    assert.deepEqual(linked.map((m) => m.id), ["2026-01-01-todo", "2026-01-02-todo-b", "2026-01-05-done", "2026-01-06-dropped"]);
    assert.deepEqual(linked.find((m) => m.id === "2026-01-06-dropped"), { id: "2026-01-06-dropped", type: "note", date: "2026-01-06", drops: ["2026-01-02-todo-b"] });
    const idx = buildChainIndex(linked);
    assert.equal(idx.get("2026-01-01-todo")!.resolution, "done");
    assert.equal(idx.get("2026-01-02-todo-b")!.resolution, "dropped");
    assert.deepEqual((await catalog.referrers("2026-01-02-todo-b")).map((m) => m.id), ["2026-01-06-dropped"]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("LanceCatalog: a read rebuilds tables written under an older catalog version (no explicit-link columns)", async () => {
  const root = tempRoot("pm-catversion-");
  try {
    const dir = join(root, ".index", "slots", "next");
    const stores = [storeOf(root, "default")];
    const todo = makeEntry(root, { id: "2026-01-01-todo", type: "todo" });
    const done = makeEntry(root, { id: "2026-01-05-done", date: "2026-01-05", follows: ["2026-01-01-todo"], closes: ["2026-01-01-todo"] });

    // A version-1 catalog: today's rows minus the three new columns, and a manifest that is fresh by mtimes.
    const db = await lancedb.connect(dir);
    const oldRows = [todo, done].map((e) => {
      const { closes: _c, drops: _d, replaces: _r, ...row } = entryRowFor(e, root);
      return row as unknown as Record<string, unknown>;
    });
    await db.createTable("entries", oldRows);
    await writeManifest(dir, { ...(await manifestFor(db, await scanDirMtimes(stores, root), null)), catalogVersion: 1 });
    writeFileSync(join(dir, "meta.json"), JSON.stringify({ ...SLOT_META_V1 }));

    const catalog = await LanceCatalog.open({ slot: "next", dir, root, stores, mode: "postings" });
    const idx = buildChainIndex(await catalog.linked());
    assert.equal(idx.get("2026-01-01-todo")!.resolution, "done", "the rebuilt catalog carries closes");
    assert.equal((await readManifest(dir))?.catalogVersion, CATALOG_VERSION, "the manifest records the current version");
    const meta = JSON.parse(readFileSync(join(dir, "meta.json"), "utf8")) as Record<string, unknown>;
    assert.deepEqual(meta, { ...SLOT_META_V1, catalogVersion: CATALOG_VERSION }, "meta.json records it too, so the next write does not rebuild again");
    assert.deepEqual(await catalog.refresh(), { refreshed: false }, "a current catalog is not rebuilt again");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

const SLOT_META_V1 = { format: 2, indexVersion: 6, embedderId: "fake", dim: 8, catalogVersion: 1, vectorIndex: "flat", headerTable: false, lexical: "fts", builtAt: "2026-01-01T00:00:00.000Z" };

/** A version-1 entries table: today's rows minus the explicit link columns. */
async function writeV1Entries(db: lancedb.Connection, root: string, entries: MemoryEntry[]): Promise<void> {
  await db.createTable("entries", entries.map((e) => {
    const { closes: _c, drops: _d, replaces: _r, ...row } = entryRowFor(e, root);
    return row as unknown as Record<string, unknown>;
  }));
}

test("catalogOutdated: no table, a version mismatch, a missing column, a current catalog", async () => {
  const root = tempRoot("pm-catoutdated-");
  try {
    const dir = join(root, "slot");
    const stores = [storeOf(root, "default")];
    const e = makeEntry(root, { id: "2026-01-01-a" });
    const db = await lancedb.connect(dir);
    assert.equal(await catalogOutdated(db, null), false, "nothing to migrate when there is no table");
    await writeV1Entries(db, root, [e]);
    const current = await manifestFor(db, await scanDirMtimes(stores, root), null);
    assert.equal(await catalogOutdated(db, null), true, "a missing manifest cannot pass an old table off as current");
    assert.equal(await catalogOutdated(db, current), true, "even a manifest claiming the current version does not");
    await dropCatalogTables(db);
    await syncCatalogTables(db, [e], { root });
    assert.equal(await catalogOutdated(db, null), false, "a current table needs no manifest to be read");
    assert.equal(await catalogOutdated(db, { ...current, catalogVersion: CATALOG_VERSION - 1 }), true, "another version is rebuilt");
    assert.equal(await catalogOutdated(db, current), false);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("LanceCatalog: a v1 table with a missing manifest is rebuilt, not labelled v2", async () => {
  const root = tempRoot("pm-catnomanifest-");
  try {
    const dir = join(root, ".index", "slots", "next");
    const stores = [storeOf(root, "default")];
    const todo = makeEntry(root, { id: "2026-01-01-todo", type: "todo" });
    const done = makeEntry(root, { id: "2026-01-05-done", date: "2026-01-05", follows: ["2026-01-01-todo"], closes: ["2026-01-01-todo"] });
    await writeV1Entries(await lancedb.connect(dir), root, [todo, done]); // and no manifest at all

    const catalog = await LanceCatalog.open({ slot: "next", dir, root, stores, mode: "postings" });
    assert.equal(buildChainIndex(await catalog.linked()).get("2026-01-01-todo")!.resolution, "done");
    assert.equal(await catalogOutdated(await lancedb.connect(dir), await readManifest(dir)), false, "the rebuilt table has every column");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("LanceCatalog: an upgrade interrupted after dropping entries rebuilds both tables, no duplicate file rows", async () => {
  const root = tempRoot("pm-catinterrupt-");
  try {
    const dir = join(root, ".index", "slots", "next");
    const stores = [storeOf(root, "default")];
    makeEntry(root, { id: "2026-01-01-a" });
    makeEntry(root, { id: "2026-01-02-b", date: "2026-01-02" });
    const gone = makeEntry(root, { id: "2026-01-03-gone", date: "2026-01-03" });
    await LanceCatalog.open({ slot: "next", dir, root, stores, mode: "postings" });
    const db = await lancedb.connect(dir);
    assert.equal(await (await openCatalogTables(db)).files!.countRows(), 3);

    // The old drop order stopped half-way: entries gone, files kept, the manifest still v1.
    await db.dropTable("entries");
    const manifest = await readManifest(dir);
    await writeManifest(dir, { ...manifest!, catalogVersion: 1 });
    unlinkSync(gone.path); // and an entry went away meanwhile

    const catalog = await LanceCatalog.open({ slot: "next", dir, root, stores, mode: "postings" });
    assert.equal(await catalog.count(), 2);
    assert.deepEqual(await fileRelpaths(db), [
      relative(root, join(storeDirOf(root, "default"), "entries", "2026", "01", "2026-01-01-a.md")),
      relative(root, join(storeDirOf(root, "default"), "entries", "2026", "01", "2026-01-02-b.md")),
    ], "one file row per copy on disk — nothing duplicated, nothing orphaned");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("LanceCatalog and LegacyCatalog agree: referrers() sees blocked_by and parent, and the metas carry them", async () => {
  const root = tempRoot("pm-cattask-");
  try {
    const dir = join(root, ".index", "slots", "next");
    const stores = [storeOf(root, "default")];
    const entries = [
      makeEntry(root, { id: "2026-01-01-blocker", type: "todo" }),
      makeEntry(root, { id: "2026-01-02-parent", date: "2026-01-02", type: "todo" }),
      makeEntry(root, { id: "2026-01-03-child", date: "2026-01-03", type: "todo", blocked_by: ["2026-01-01-blocker"], parent: "2026-01-02-parent" }),
      makeEntry(root, { id: "2026-01-04-plain", date: "2026-01-04", type: "todo" }),
    ];
    const lance = await LanceCatalog.open({ slot: "next", dir, root, stores, mode: "postings" });
    const legacy = new LegacyCatalog("legacy", dir, { load: async () => entries });
    for (const [target, expected] of [
      ["2026-01-01-blocker", ["2026-01-03-child"]],
      ["2026-01-02-parent", ["2026-01-03-child"]],
      ["2026-01-04-plain", []],
    ] as const) {
      assert.deepEqual((await lance.referrers(target)).map((m) => m.id), expected, `lance referrers(${target})`);
      assert.deepEqual((await legacy.referrers(target)).map((m) => m.id), expected, `legacy referrers(${target})`);
    }
    const [lm] = await lance.byIds(["2026-01-03-child"]);
    const [gm] = await legacy.byIds(["2026-01-03-child"]);
    assert.deepEqual(lm!.blocked_by, ["2026-01-01-blocker"]);
    assert.equal(lm!.parent, "2026-01-02-parent");
    assert.deepEqual(lm, gm, "the two adapters emit the same meta");
    assert.equal("blocked_by" in (await lance.byIds(["2026-01-04-plain"]))[0]!, false, "absent fields stay absent");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("LanceCatalog: a catalog written at version 2 (no blocked_by / parent columns) is rebuilt on read", async () => {
  const root = tempRoot("pm-catv2-");
  try {
    const dir = join(root, ".index", "slots", "next");
    const stores = [storeOf(root, "default")];
    const blocker = makeEntry(root, { id: "2026-01-01-blocker", type: "todo" });
    const child = makeEntry(root, { id: "2026-01-03-child", date: "2026-01-03", type: "todo", blocked_by: ["2026-01-01-blocker"], parent: "2026-01-01-blocker" });
    const db = await lancedb.connect(dir);
    await db.createTable("entries", [blocker, child].map((e) => {
      const { blocked_by: _b, parent: _p, ...row } = entryRowFor(e, root);
      return row as unknown as Record<string, unknown>;
    }));
    await writeManifest(dir, { ...(await manifestFor(db, await scanDirMtimes(stores, root), null)), catalogVersion: 2 });
    writeFileSync(join(dir, "meta.json"), JSON.stringify({ ...SLOT_META_V1, catalogVersion: 2 }));

    const catalog = await LanceCatalog.open({ slot: "next", dir, root, stores, mode: "postings" });
    assert.deepEqual((await catalog.referrers("2026-01-01-blocker")).map((m) => m.id), ["2026-01-03-child"]);
    assert.equal((await readManifest(dir))?.catalogVersion, CATALOG_VERSION);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
