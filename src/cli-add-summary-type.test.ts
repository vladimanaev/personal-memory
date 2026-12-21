import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import matter from "gray-matter";
import { REPO, STORE_MOD, runInStore, seedStore, type SeedEntry } from "./test-store.js";

const ENV = {
  ...process.env,
  MEMORY_EMBEDDINGS: "fake",
  MEMORY_QUIET: "1",
  GIT_AUTHOR_NAME: "t", GIT_AUTHOR_EMAIL: "t@example.com",
  GIT_COMMITTER_NAME: "t", GIT_COMMITTER_EMAIL: "t@example.com",
};

function run(cwd: string, args: string[]): { status: number; stdout: string; stderr: string } {
  try {
    const stdout = execFileSync(process.execPath, ["--import", join(REPO, "node_modules", "tsx", "dist", "loader.mjs"), join(REPO, "src", "cli.ts"), ...args], {
      cwd, env: ENV, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"],
    });
    return { status: 0, stdout, stderr: "" };
  } catch (err) {
    const e = err as { status: number; stdout: string; stderr: string };
    return { status: e.status, stdout: e.stdout, stderr: e.stderr };
  }
}

/** Every entry file of a graph as paths relative to its root, entries/ and summaries/ alike. */
function files(root: string, graphDir = "memory"): string[] {
  const out: string[] = [];
  const walk = (dir: string, prefix: string) => {
    for (const d of readdirSync(dir, { withFileTypes: true })) {
      if (d.name === ".git") continue;
      if (d.isDirectory()) walk(join(dir, d.name), `${prefix}${d.name}/`);
      else if (/^(entries|summaries)\/.*\.md$/.test(prefix + d.name)) out.push(prefix + d.name);
    }
  };
  walk(join(root, graphDir), "");
  return out.sort();
}

function fixture(entries: SeedEntry[]): string {
  const root = mkdtempSync(join(tmpdir(), "pm-add-summary-"));
  seedStore(root, entries);
  runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`);
  return root;
}

const NOTE = "2026-03-01-vendor-recap";
const SID = "gmail:thread-1";
const NOTE_FILE = `entries/2026/03/${NOTE}.md`;
const note: SeedEntry = {
  id: NOTE, date: "2026-03-01", type: "note", title: "Vendor recap", people: ["ana-levi"],
  body: "The vendor sent the first draft.", source_ids: [SID],
};

/** The store still takes captures: two files under one id fail every later add. */
function assertStoreHealthy(root: string) {
  const r = run(root, ["add", "--title", "Office move", "--type", "note", "--date", "2026-03-09",
    "--body", "Desks move to the third floor.", "--force-new"]);
  assert.equal(r.status, 0, r.stderr);
}

test("add: a source-id re-capture typed summary refreshes the note where it is", { timeout: 300_000 }, () => {
  const root = fixture([{ ...note, graphs: ["default", "team-x"] }]);
  try {
    const r = run(root, ["add", "--title", "Vendor recap", "--type", "summary", "--date", "2026-03-04",
      "--source-ids", SID, "--body", "The vendor sent the final draft."]);
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, new RegExp(`--type summary ignored: ${NOTE} stays a note`));
    assert.deepEqual(files(root), [NOTE_FILE]);
    assert.deepEqual(files(root, "memory-graphs/team-x"), [NOTE_FILE]);
    const written = matter(readFileSync(join(root, "memory", NOTE_FILE), "utf8"));
    assert.equal(written.data.type, "note");
    assert.match(written.content, /final draft/);
    assertStoreHealthy(root);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("add --update: neither direction crosses between entries/ and summaries/", { timeout: 300_000 }, () => {
  const digest: SeedEntry = {
    id: "summary-tag-vendor", date: "2026-03-02", type: "summary", title: "Rolling summary — #vendor", body: "One recap so far.",
  };
  const root = fixture([note, digest]);
  try {
    const before = files(root);
    for (const [id, type, kept] of [[NOTE, "summary", "a note"], [digest.id, "note", "a summary"]] as const) {
      const r = run(root, ["add", "--update", id, "--type", type, "--title", "Vendor", "--body", `Now about ${type}.`]);
      assert.equal(r.status, 0, r.stderr);
      assert.match(r.stdout, new RegExp(`--type ${type} ignored: ${id} stays ${kept}`));
      assert.deepEqual(files(root), before);
    }
    assertStoreHealthy(root);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("add: other retypes of a note, and a new summary, still work", { timeout: 300_000 }, () => {
  const root = fixture([note]);
  try {
    const retyped = run(root, ["add", "--title", "Vendor recap", "--type", "decision", "--source-ids", SID, "--body", "We chose alpha."]);
    assert.equal(retyped.status, 0, retyped.stderr);
    assert.doesNotMatch(retyped.stdout, /ignored/);
    assert.equal(matter(readFileSync(join(root, "memory", NOTE_FILE), "utf8")).data.type, "decision");
    const fresh = run(root, ["add", "--id", "summary-q1", "--title", "Quarter so far", "--type", "summary",
      "--date", "2026-03-31", "--body", "Alpha was chosen.", "--force-new"]);
    assert.equal(fresh.status, 0, fresh.stderr);
    assert.deepEqual(files(root), [NOTE_FILE, "summaries/summary-q1.md"]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
