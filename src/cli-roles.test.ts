import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import matter from "gray-matter";
import { FrontmatterSchema } from "./schema.js";
import { formatRoles, mergeRoles, parseRoleFlags, rolePeople } from "./roles.js";
import { REPO, STORE_MOD, runInStore, seedStore, type SeedEntry } from "./test-store.js";

/**
 * `owner` / `owed_to` / `raised_by` on an open item (#54): the pure helpers,
 * the schema's guards, and end to end what `add` writes, what `list`, `open`
 * and recall show and filter, a slug merge, and entries written without the
 * fields reading exactly as before.
 */

function run(cwd: string, args: string[]): { status: number; stdout: string; stderr: string } {
  try {
    const stdout = execFileSync(process.execPath, ["--import", join(REPO, "node_modules", "tsx", "dist", "loader.mjs"), join(REPO, "src", "cli.ts"), ...args], {
      cwd,
      env: { ...process.env, MEMORY_EMBEDDINGS: "fake", MEMORY_QUIET: "1" },
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    });
    return { status: 0, stdout, stderr: "" };
  } catch (err) {
    const e = err as { status: number; stdout: string; stderr: string };
    return { status: e.status, stdout: e.stdout, stderr: e.stderr };
  }
}

function cli(cwd: string, args: string[]): string {
  const r = run(cwd, args);
  assert.equal(r.status, 0, `${args.join(" ")} failed: ${r.stderr}`);
  return r.stdout;
}

function refused(cwd: string, args: string[], message: RegExp): void {
  const r = run(cwd, args);
  assert.notEqual(r.status, 0, `${args.join(" ")} should have been refused`);
  assert.match(r.stderr, message);
}

const fileOf = (root: string, id: string) => {
  const [y, m] = id.split("-");
  return join(root, "memory", "entries", y!, m!, `${id}.md`);
};
const frontmatter = (root: string, id: string) => matter(readFileSync(fileOf(root, id), "utf8")).data;
const BASE = { id: "2026-03-01-a", date: "2026-03-01", type: "todo", title: "A todo" };

// --- the helpers -----------------------------------------------------------------------

test("roles: flags are checked before anything is merged", () => {
  assert.deepEqual(parseRoleFlags({ owner: "ana-levi", "owed-to": "unknown", "owner-confidence": "low" }),
    { set: { owner: "ana-levi", owed_to: "unknown" }, low: { owner: true } });
  assert.throws(() => parseRoleFlags({ owner: " " }), /--owner needs a slug, or unknown/);
  assert.throws(() => parseRoleFlags({ "raised-by": "Ana Levi" }), /--raised-by must be a lower-kebab slug/);
  assert.throws(() => parseRoleFlags({ "owner-confidence": "low" }), /--owner-confidence needs --owner/);
  assert.throws(() => parseRoleFlags({ owner: "ana-levi", "owner-confidence": "high" }), /takes only 'low'/);
});

test("roles: a merge keeps unnamed roles, a named one replaces its confidence, other types refuse or drop", () => {
  const target = { owner: "ana-levi", owner_confidence: "low" as const, raised_by: "boris-cohen" };
  assert.deepEqual(mergeRoles({ set: {}, low: {} }, target, "todo"), target);
  assert.deepEqual(mergeRoles({ set: { owner: "dana-ray" }, low: {} }, target, "todo"),
    { owner: "dana-ray", raised_by: "boris-cohen" }, "given again without -confidence low: now stated");
  assert.throws(() => mergeRoles({ set: { owner: "ana-levi" }, low: {} }, undefined, "note"), /--owner applies only to todo \/ pending-decision/);
  assert.deepEqual(mergeRoles({ set: {}, low: {} }, target, "decision"), {}, "retyped out of the open types: inherited roles drop");
});

test("roles: every named role is a person, except unknown and a team owed_to", () => {
  assert.deepEqual(rolePeople({ owner: "ana-levi", owed_to: "finance", raised_by: "unknown" }, ["finance"]), ["ana-levi"]);
  assert.deepEqual(rolePeople({ owner: "ana-levi", owed_to: "boris-cohen", raised_by: "ana-levi" }, []), ["ana-levi", "boris-cohen"]);
  assert.equal(formatRoles({ owner: "ana-levi", owed_to: "finance", owed_to_confidence: "low" }), "owner ana-levi · owed to finance (low)");
  assert.equal(formatRoles({}), "");
});

test("schema: roles only on an open item, and a confidence only with its role", () => {
  assert.equal(FrontmatterSchema.safeParse({ ...BASE, owner: "ana-levi", owed_to: "unknown", owner_confidence: "low" }).success, true);
  const onNote = FrontmatterSchema.safeParse({ ...BASE, type: "note", owner: "ana-levi" });
  assert.equal(onNote.success, false);
  assert.match(onNote.error!.issues[0]!.message, /owner applies only to todo \/ pending-decision/);
  const loose = FrontmatterSchema.safeParse({ ...BASE, raised_by_confidence: "low" });
  assert.match(loose.error!.issues[0]!.message, /raised_by_confidence needs raised_by/);
  assert.equal(FrontmatterSchema.safeParse({ ...BASE, owner: "Ana" }).success, false, "a slug, or unknown");
  assert.equal(FrontmatterSchema.safeParse({ ...BASE, owner: "ana-levi", owner_confidence: "high" }).success, false);
});

// --- end to end ------------------------------------------------------------------------

const OLD = "2026-01-01-book-the-room";
const ENTRIES: SeedEntry[] = [
  { id: OLD, date: "2026-01-01", type: "todo", title: "Book the room", body: "Book a room for the review.", people: ["ana-levi"] },
];

test("add, list, open, recall and a slug merge carry the roles; old entries read as before", { timeout: 300_000 }, () => {
  const root = mkdtempSync(join(tmpdir(), "pm-cli-roles-"));
  try {
    seedStore(root, ENTRIES);
    runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`);
    const listBefore = cli(root, ["list"]);

    // --- each flag writes; named roles join people, unknown does not; a team owed_to stays a team ---
    cli(root, ["add", "--type", "todo", "--title", "Send the readout", "--date", "2026-02-01", "--people", "dana-ray",
      "--owner", "ana-levi", "--owed-to", "boris-cohen", "--raised-by", "boris-cohen", "--owner-confidence", "low", "--body", "Quarterly."]);
    const READOUT = "2026-02-01-send-the-readout";
    const fm = frontmatter(root, READOUT);
    assert.deepEqual([fm.owner, fm.owed_to, fm.raised_by, fm.owner_confidence], ["ana-levi", "boris-cohen", "boris-cohen", "low"]);
    assert.deepEqual(fm.people, ["dana-ray", "ana-levi", "boris-cohen"]);

    cli(root, ["add", "--type", "pending-decision", "--title", "Pick a vendor", "--date", "2026-02-01", "--teams", "finance",
      "--owner", "unknown", "--owed-to", "finance", "--body", "Two offers."]);
    const VENDOR = "2026-02-01-pick-a-vendor";
    const v = frontmatter(root, VENDOR);
    assert.deepEqual([v.owner, v.owed_to, v.people, v.teams], ["unknown", "finance", [], ["finance"]]);

    // --- refusals ---
    refused(root, ["add", "--type", "note", "--title", "Context", "--owner", "ana-levi", "--body", "x"],
      /--owner applies only to todo \/ pending-decision entries \(this one is a note\)/);
    refused(root, ["add", "--type", "todo", "--title", "Empty", "--owed-to", "", "--body", "x"], /--owed-to needs a slug, or unknown/);
    refused(root, ["add", "--type", "todo", "--title", "Unsure", "--owner-confidence", "low", "--body", "x"], /needs --owner/);

    // --- --update merges: a named role replaces (and drops its confidence), the others stay ---
    cli(root, ["add", "--update", READOUT, "--title", "Send the readout", "--owner", "dana-ray", "--body", "Dana takes it."]);
    const u = frontmatter(root, READOUT);
    assert.deepEqual([u.owner, u.owner_confidence, u.owed_to, u.raised_by], ["dana-ray", undefined, "boris-cohen", "boris-cohen"]);
    cli(root, ["add", "--update", OLD, "--title", "Book the room", "--raised-by", "unknown", "--body", "Book a room for the review."]);
    assert.equal(frontmatter(root, OLD).raised_by, "unknown");

    // --- list: rows unchanged unless roles are asked for; filters by role ---
    const plain = cli(root, ["list", "--type", "todo"]);
    assert.doesNotMatch(plain, /owner /, "no roles unless asked: row parsers anchor on the path");
    assert.match(plain, /\(memory\/entries\/2026\/02\/2026-02-01-send-the-readout\.md\)$/m);
    assert.match(cli(root, ["list", "--roles"]), /send-the-readout\.md\)  owner dana-ray · owed to boris-cohen · raised by boris-cohen$/m);
    const owned = cli(root, ["list", "--owner", "dana-ray"]);
    assert.match(owned, /Send the readout/);
    assert.doesNotMatch(owned, /Pick a vendor|Book the room/);
    assert.match(cli(root, ["list", "--owed-to", "finance"]), /Pick a vendor/);
    assert.match(cli(root, ["list", "--owner", "unknown"]), /Pick a vendor/);
    assert.match(cli(root, ["list", "--owner", "nobody"]), /^0 entries$/m);
    // a person on the entry who does not hold the role is not a match (the people prefilter is only a shortcut)
    assert.match(cli(root, ["list", "--owner", "boris-cohen"]), /^0 entries$/m, "boris is owed to and raised by, not the owner");
    assert.match(cli(root, ["list", "--owner", "ana-levi"]), /^0 entries$/m, "ana is in people, no longer the owner");

    // --- open: JSON and text carry the roles; filters by role ---
    const openJson = JSON.parse(cli(root, ["open", "--format", "json"])) as { items: Record<string, unknown>[] };
    const readout = openJson.items.find((i) => i.id === READOUT)!;
    assert.deepEqual([readout.owner, readout.owed_to, readout.raised_by], ["dana-ray", "boris-cohen", "boris-cohen"]);
    assert.equal(openJson.items.find((i) => i.id === VENDOR)!.owed_to, "finance");
    assert.match(cli(root, ["open"]), /^ {4}owner dana-ray · owed to boris-cohen · raised by boris-cohen$/m);
    const owedToBoris = JSON.parse(cli(root, ["open", "--owed-to", "boris-cohen", "--format", "json"])) as { items: { id: string }[] };
    assert.deepEqual(owedToBoris.items.map((i) => i.id), [READOUT]);

    // --- recall: JSON hits carry the roles ---
    const hits = (JSON.parse(cli(root, ["recall", "send the readout", "--format", "json"])) as { hits: Record<string, unknown>[] }).hits;
    assert.equal(hits.find((h) => h.id === READOUT)!.owner, "dana-ray");

    // --- a person slug merge renames the role that names it ---
    cli(root, ["slugs", "merge", "--kind", "person", "--from", "boris-cohen", "--to", "boris-c", "--create-target"]);
    const merged = frontmatter(root, READOUT);
    assert.deepEqual([merged.owed_to, merged.raised_by], ["boris-c", "boris-c"]);
    assert.ok((merged.people as string[]).includes("boris-c") && !(merged.people as string[]).includes("boris-cohen"));

    // --- an entry written without the fields reads as before ---
    assert.match(listBefore, /Book the room  \[open\]  \(memory\/entries\/2026\/01\/2026-01-01-book-the-room\.md\)/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
