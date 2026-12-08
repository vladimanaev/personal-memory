import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import matter from "gray-matter";
import { FrontmatterSchema, unknownFrontmatter } from "./schema.js";
import { REPO, STORE_MOD, md, runInStore } from "./test-store.js";

const ENV = {
  ...process.env,
  MEMORY_EMBEDDINGS: "fake",
  MEMORY_QUIET: "1",
  GIT_AUTHOR_NAME: "t", GIT_AUTHOR_EMAIL: "t@example.com",
  GIT_COMMITTER_NAME: "t", GIT_COMMITTER_EMAIL: "t@example.com",
};

function run(cwd: string, args: string[], env: Record<string, string> = {}): { status: number; stdout: string; stderr: string } {
  try {
    const stdout = execFileSync(process.execPath, ["--import", join(REPO, "node_modules", "tsx", "dist", "loader.mjs"), join(REPO, "src", "cli.ts"), ...args], {
      cwd, env: { ...ENV, ...env }, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"],
    });
    return { status: 0, stdout, stderr: "" };
  } catch (err) {
    const e = err as { status: number; stdout: string; stderr: string };
    return { status: e.status, stdout: e.stdout, stderr: e.stderr };
  }
}

function cli(cwd: string, args: string[], env: Record<string, string> = {}): string {
  const r = run(cwd, args, env);
  assert.equal(r.status, 0, `${args.join(" ")} failed: ${r.stderr}`);
  return r.stdout;
}

const git = (dir: string, ...args: string[]) => execFileSync("git", ["-C", dir, ...args], { env: ENV, encoding: "utf8" }).trim();

const KNOWN = Object.keys(FrontmatterSchema.shape);

const BASE = { id: "2026-03-01-a", date: "2026-03-01", type: "note", title: "A note" };

// --- schema ------------------------------------------------------------------

test("schema: an unknown key is accepted and kept as read, nested values included", () => {
  const parsed = FrontmatterSchema.parse({ ...BASE, owner: "ana-levi", review: { cadence: "quarterly" } });
  assert.equal(parsed["owner"], "ana-levi");
  assert.deepEqual(parsed["review"], { cadence: "quarterly" });
  assert.deepEqual(unknownFrontmatter(parsed), { owner: "ana-levi", review: { cadence: "quarterly" } });
});

test("schema: known keys stay strict — a wrong type or value on one still fails", () => {
  for (const bad of [{ tags: "vendors" }, { type: "memo" }, { due: "2026-13-01" }, { date: "March 1" }, { people: ["Ana Levi"] }, { title: "" }]) {
    assert.equal(FrontmatterSchema.safeParse({ ...BASE, owner: "ana-levi", ...bad }).success, false, JSON.stringify(bad));
  }
});

test("schema: a key named like a derived entry field is refused, not kept", () => {
  for (const key of ["body", "path", "paths", "graphs", "graph", "hash", "variants"]) {
    const r = FrontmatterSchema.safeParse({ ...BASE, [key]: "x" });
    assert.equal(r.success, false, key);
    assert.match(r.error!.issues[0]!.message, /reserved/, key);
  }
});

test("unknownFrontmatter: leaves known and derived fields out", () => {
  const entry = { ...BASE, people: [], teams: [], tags: [], body: "b", path: "/p", paths: {}, graphs: ["default"], variants: {}, owner: "x" };
  assert.deepEqual(unknownFrontmatter(entry), { owner: "x" });
});

test("rewrites keep the order of known keys: schema order, unknown keys after them", () => {
  const parsed = FrontmatterSchema.parse({ owner: "x", title: "T", id: "2026-03-01-a", type: "note", date: "2026-03-01", tags: [] });
  assert.deepEqual(Object.keys(parsed), ["id", "date", "type", "title", "people", "teams", "tags", "owner"]);
});

// --- every rewrite path ---------------------------------------------------------

const PENDING = "2026-03-01-vendor-pending";
const NOTE = "2026-03-02-vendor-note";
const DECISION = "2026-03-03-vendor-decision";
const PENDING_EXTRA = { owner: "ana-levi", review: { cadence: "quarterly" } };
const NOTE_EXTRA = { owner: "boris-cohen" };
const DECISION_EXTRA = { x_origin: "newer-version" };

function entryFile(root: string, graph: string, id: string, summary = false): string {
  const store = graph === "default" ? join(root, "memory") : join(root, "memory-graphs", graph);
  return summary ? join(store, "summaries", `${id}.md`) : join(store, "entries", id.slice(0, 4), id.slice(5, 7), `${id}.md`);
}

function write(file: string, fm: Record<string, unknown>, body: string): void {
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, md(fm, body), "utf8");
}

function seed(root: string): void {
  const pending = { id: PENDING, date: "2026-03-01", type: "pending-decision", title: "Pick a vendor", people: ["ana-levi"], teams: [], tags: ["vendors"], ...PENDING_EXTRA };
  write(entryFile(root, "default", PENDING), pending, "Which vendor do we sign with?");
  write(entryFile(root, "team-x", PENDING), pending, "Which vendor do we sign with?");
  write(entryFile(root, "default", NOTE), { id: NOTE, date: "2026-03-02", type: "note", title: "Vendor shortlist", people: [], teams: [], tags: ["vendors", "vendor"], source_ids: ["slack:C9:2.0"], ...NOTE_EXTRA }, "Two vendors left.");
  write(entryFile(root, "default", DECISION), { id: DECISION, date: "2026-03-03", type: "decision", title: "Vendor chosen", people: ["ana-levi"], teams: [], tags: ["vendors"], ...DECISION_EXTRA }, "We sign with the first vendor.");
  mkdirSync(join(root, "memory-graphs", "team-x"), { recursive: true });
  writeFileSync(join(root, "memory-graphs", "team-x", "GRAPH.md"), "---\nname: team-x\n---\n\nTest graph.\n", "utf8");
  for (const dir of [join(root, "memory"), join(root, "memory-graphs", "team-x")]) {
    git(dir, "init", "-q");
    git(dir, "add", "-A");
    git(dir, "commit", "-q", "-m", "seed");
  }
}

/** The file's unknown keys equal `extra`, and its known keys sit in schema order. */
function assertKept(file: string, extra: Record<string, unknown>, step: string): void {
  const data = matter(readFileSync(file, "utf8")).data;
  assert.deepEqual(unknownFrontmatter(data), extra, `${step}: unknown keys in ${file}`);
  const known = Object.keys(data).filter((k) => KNOWN.includes(k));
  assert.deepEqual(known, [...known].sort((a, b) => KNOWN.indexOf(a) - KNOWN.indexOf(b)), `${step}: known key order`);
}

test("every rewrite path writes unknown frontmatter keys back unchanged", { timeout: 600_000 }, () => {
  const root = mkdtempSync(join(tmpdir(), "pm-unknown-fm-"));
  try {
    seed(root);
    // Loading the store no longer fails on an unknown key.
    runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`);
    assert.match(cli(root, ["list"]), /Pick a vendor/);

    const pendingCopies = () => [entryFile(root, "default", PENDING), entryFile(root, "team-x", PENDING)];

    cli(root, ["tag", PENDING, "--add", "q1"]);
    for (const f of pendingCopies()) assertKept(f, PENDING_EXTRA, "tag");

    cli(root, ["retitle", PENDING, "--title", "Pick the vendor"]);
    for (const f of pendingCopies()) assertKept(f, PENDING_EXTRA, "retitle");

    cli(root, ["due", PENDING, "2026-04-01"]);
    for (const f of pendingCopies()) assertKept(f, PENDING_EXTRA, "due");

    const note = entryFile(root, "default", NOTE);
    cli(root, ["link", NOTE, "--follows", PENDING]);
    assertKept(note, NOTE_EXTRA, "link");
    cli(root, ["unlink", NOTE, "--follows", PENDING]);
    assertKept(note, NOTE_EXTRA, "unlink");

    cli(root, ["add", "--update", NOTE, "--title", "Vendor shortlist", "--body", "One vendor left."]);
    assertKept(note, NOTE_EXTRA, "add --update");
    assert.match(readFileSync(note, "utf8"), /One vendor left\./);

    cli(root, ["add", "--source-ids", "slack:C9:2.0", "--type", "note", "--title", "Vendor shortlist", "--body", "Shortlist settled."]);
    assertKept(note, NOTE_EXTRA, "re-capture by source id");
    assert.match(readFileSync(note, "utf8"), /Shortlist settled\./);

    cli(root, ["slugs", "merge", "--kind", "tag", "--from", "vendor", "--to", "vendors"]);
    assertKept(note, NOTE_EXTRA, "slug merge");
    assert.deepEqual(matter(readFileSync(note, "utf8")).data["tags"], ["vendors"]);

    // Plain copy, then drift repair from the home.
    cli(root, ["copy", NOTE, "--to", "team-x"]);
    const sharedNote = entryFile(root, "team-x", NOTE);
    assertKept(sharedNote, NOTE_EXTRA, "copy");
    writeFileSync(sharedNote, readFileSync(sharedNote, "utf8").replace("Shortlist settled.", "Drifted."), "utf8");
    cli(root, ["graphs", "sync"]);
    assert.equal(readFileSync(sharedNote, "utf8"), readFileSync(note, "utf8"), "sync restores the home bytes");
    assertKept(sharedNote, NOTE_EXTRA, "graphs sync");

    // A declared variant (what an approved redaction writes), then a rewrite that keeps its body.
    runInStore(root, `const m = await import(${JSON.stringify(join(REPO, "src", "membership.ts"))}); console.log(JSON.stringify(await m.copyEntry({ id: ${JSON.stringify(DECISION)}, to: "team-x", variantBody: "A vendor was chosen." })));`);
    const sharedDecision = entryFile(root, "team-x", DECISION);
    assertKept(sharedDecision, DECISION_EXTRA, "variant copy");
    assert.match(String(matter(readFileSync(sharedDecision, "utf8")).data["variant_of_hash"]), /^[0-9a-f]{16}$/);
    cli(root, ["tag", DECISION, "--add", "q1"]);
    assertKept(entryFile(root, "default", DECISION), DECISION_EXTRA, "tag over a variant (home)");
    const variant = matter(readFileSync(sharedDecision, "utf8"));
    assert.equal(variant.content.trim(), "A vendor was chosen.", "the variant keeps its own body");
    assert.equal(variant.data["x_origin"], "newer-version", "tag over a variant (variant copy)");

    cli(root, ["move", DECISION, "--to", "default"]);
    assertKept(entryFile(root, "default", DECISION), DECISION_EXTRA, "move");

    // A digest re-run regenerates the summary in place.
    const summary = entryFile(root, "default", "summary-tag-vendors", true);
    cli(root, ["digest", "--tag", "vendors"]);
    const first = matter(readFileSync(summary, "utf8"));
    writeFileSync(summary, matter.stringify(first.content, { ...first.data, owner: "ana-levi" }), "utf8");
    cli(root, ["digest", "--tag", "vendors"]);
    assertKept(summary, { owner: "ana-levi" }, "digest re-run");

    // An unknown key is content: changing its value is a change the index sees.
    const decision = entryFile(root, "default", DECISION);
    writeFileSync(decision, readFileSync(decision, "utf8").replace("x_origin: newer-version", "x_origin: older-version"), "utf8");
    const stats = runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`) as { added: number };
    assert.ok(stats.added >= 1, `index re-syncs the changed entry: ${JSON.stringify(stats)}`);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a known key with a bad value still fails the store load, naming the file", { timeout: 120_000 }, () => {
  const root = mkdtempSync(join(tmpdir(), "pm-unknown-fm-bad-"));
  try {
    write(entryFile(root, "default", PENDING), { id: PENDING, date: "2026-03-01", type: "pending-decision", title: "Pick a vendor", owner: "ana-levi", due: "2026-13-01" }, "Body.");
    const r = run(root, ["index"]);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, new RegExp(`Invalid frontmatter in memory/entries/2026/03/${PENDING}\\.md`));
    assert.match(r.stderr, /due: due must be a real calendar date/);
    assert.doesNotMatch(r.stderr, /owner/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// --- catalog and UI ---------------------------------------------------------------

async function withServer<T>(cwd: string, env: Record<string, string>, fn: (base: string) => Promise<T>): Promise<T> {
  const port = 43000 + Math.floor(Math.random() * 2000);
  const child = spawn(process.execPath, ["--import", join(REPO, "node_modules", "tsx", "dist", "loader.mjs"), join(REPO, "src", "cli.ts"), "ui", "--port", String(port), "--no-open"], {
    cwd,
    env: { ...process.env, MEMORY_EMBEDDINGS: "fake", MEMORY_UI_MAINTENANCE_STARTUP_DELAY_MS: "3600000", ...env },
    stdio: ["ignore", "pipe", "pipe"],
  });
  const base = `http://127.0.0.1:${port}`;
  try {
    for (let i = 0; i < 100; i++) {
      try {
        await fetch(`${base}/api/data`);
        break;
      } catch {
        // not up yet
      }
      await new Promise((r) => setTimeout(r, 200));
    }
    return await fn(base);
  } finally {
    child.kill("SIGTERM");
  }
}

test("catalog slots and the UI load a store with unknown keys; the UI payload leaves them out", { timeout: 300_000 }, async () => {
  const root = mkdtempSync(join(tmpdir(), "pm-unknown-fm-ui-"));
  try {
    // `chain` and `ghost` are fields the UI derives: an unknown key by those names must not pass for them.
    write(entryFile(root, "default", NOTE), { id: NOTE, date: "2026-03-02", type: "note", title: "Vendor shortlist", people: [], teams: [], tags: ["vendors"], owner: "boris-cohen", chain: "not-an-annotation", ghost: true }, "Two vendors left.");
    write(entryFile(root, "default", DECISION), { id: DECISION, date: "2026-03-03", type: "decision", title: "Vendor chosen", people: [], teams: [], tags: ["vendors"], follows: [NOTE], x_origin: "newer-version" }, "We sign.");
    runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`, { MEMORY_INDEX_SLOT: "legacy" });
    cli(root, ["index", "--build", "next"]);
    for (const slot of ["legacy", "next"]) {
      assert.match(cli(root, ["list"], { MEMORY_INDEX_SLOT: slot }), /Vendor shortlist/, `list on ${slot}`);
      const hydrated = runInStore(root, `const c = await import(${JSON.stringify(join(REPO, "src", "catalog.ts"))}); const cat = await c.openCatalog(); const es = await cat.hydrate(await cat.byIds([${JSON.stringify(NOTE)}])); console.log(JSON.stringify(es[0]));`, { MEMORY_INDEX_SLOT: slot }) as Record<string, unknown>;
      assert.equal(hydrated["owner"], "boris-cohen", `hydrate keeps unknown keys on ${slot}`);
    }

    const data = await withServer(root, { MEMORY_INDEX_SLOT: "next" }, async (base) =>
      (await (await fetch(`${base}/api/data`)).json()) as { entries: Record<string, unknown>[] });
    const note = data.entries.find((e) => e["id"] === NOTE)!;
    assert.ok(note, "/api/data lists the entry");
    assert.equal(note["owner"], undefined);
    assert.equal(note["ghost"], undefined);
    assert.deepEqual((note["chain"] as { next: string[] }).next, [DECISION], "chain is the derived annotation");
    assert.equal(data.entries.find((e) => e["id"] === DECISION)!["x_origin"], undefined);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
