import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import matter from "gray-matter";
import { REPO, STORE_MOD, runInStore, seedStore, type SeedEntry } from "./test-store.js";

/**
 * `add --closes | --drops | --replaces` end to end: what lands in the file,
 * what `open` and `list` report afterwards, the write guards under each
 * flag's own name, `--update` merging, `unlink`, and entries written without
 * the fields reading exactly as before.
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
const openIds = (root: string) =>
  (JSON.parse(cli(root, ["open", "--format", "json", "--limit", "100"])) as { items: { id: string }[] }).items.map((i) => i.id).sort();

const READOUT = "2026-01-01-send-the-readout";
const DECK = "2026-01-01-update-the-deck";
const OFFSITE = "2026-01-01-plan-the-offsite";
const VENDOR = "2026-01-01-pick-a-vendor";
const MEMO = "2026-01-01-background-memo";
const LEGACY = "2026-01-01-book-the-room";
const LEGACY_NOTE = "2026-01-02-room-booked";
const LATE = "2026-02-01-later-todo";

const ENTRIES: SeedEntry[] = [
  { id: READOUT, date: "2026-01-01", type: "todo", title: "Send the readout", body: "Write and send the quarterly readout." },
  { id: DECK, date: "2026-01-01", type: "todo", title: "Update the deck", body: "Refresh the sales deck figures." },
  { id: OFFSITE, date: "2026-01-01", type: "todo", title: "Plan the offsite", body: "Pick a venue and an agenda." },
  { id: VENDOR, date: "2026-01-01", type: "pending-decision", title: "Pick a vendor", body: "Two offers on the table." },
  { id: MEMO, date: "2026-01-01", type: "note", title: "Background memo", body: "Context only." },
  // Written the old way: a note following a todo closes it by type.
  { id: LEGACY, date: "2026-01-01", type: "todo", title: "Book the room", body: "Book a room for the review." },
  { id: LEGACY_NOTE, date: "2026-01-02", type: "note", title: "Room booked", body: "Booked.", follows: [LEGACY] },
  { id: LATE, date: "2026-02-01", type: "todo", title: "Later todo", body: "Raised in February." },
];

test("add --closes/--drops/--replaces: file, status, open, list, guards, update, unlink", { timeout: 300_000 }, () => {
  const root = mkdtempSync(join(tmpdir(), "pm-cli-outcomes-"));
  try {
    seedStore(root, ENTRIES);
    runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`);
    const legacyBefore = [readFileSync(fileOf(root, LEGACY), "utf8"), readFileSync(fileOf(root, LEGACY_NOTE), "utf8")];
    assert.deepEqual(openIds(root), [DECK, LATE, OFFSITE, READOUT, VENDOR].sort(), "the old-style closure already reads as resolved");

    // --- each flag writes its field AND the implied follows ---
    cli(root, ["add", "--type", "note", "--title", "Readout sent", "--date", "2026-01-10", "--closes", READOUT, "--body", "Sent it."]);
    const DONE = "2026-01-10-readout-sent";
    assert.deepEqual(frontmatter(root, DONE).closes, [READOUT]);
    assert.deepEqual(frontmatter(root, DONE).follows, [READOUT], "closes implies follows");

    cli(root, ["add", "--type", "note", "--title", "Offsite cancelled", "--date", "2026-01-10", "--drops", OFFSITE, "--body", "No offsite this year."]);
    const DROPPED = "2026-01-10-offsite-cancelled";
    assert.deepEqual(frontmatter(root, DROPPED).drops, [OFFSITE]);
    assert.deepEqual(frontmatter(root, DROPPED).follows, [OFFSITE]);

    cli(root, ["add", "--type", "todo", "--title", "Update the deck next sprint", "--date", "2026-01-10", "--replaces", DECK, "--follows", MEMO, "--body", "Moved to next sprint."]);
    const CARRIED = "2026-01-10-update-the-deck-next-sprint";
    assert.deepEqual(frontmatter(root, CARRIED).replaces, [DECK]);
    assert.deepEqual(frontmatter(root, CARRIED).follows, [MEMO, DECK], "explicit --follows kept, replaces added");

    cli(root, ["add", "--type", "decision", "--title", "Vendor A chosen", "--date", "2026-01-10", "--closes", VENDOR, "--body", "Going with A."]);
    const DECIDED = "2026-01-10-vendor-a-chosen";

    // --- open: closed items leave; the replacing todo is open on its own ---
    assert.deepEqual(openIds(root), [CARRIED, LATE].sort());

    // --- list shows the stated outcome; the inferred closure keeps its old marker ---
    const todos = cli(root, ["list", "--type", "todo"]);
    assert.match(todos, new RegExp(`Send the readout  \\[done → ${DONE}\\]`));
    assert.match(todos, new RegExp(`Plan the offsite  \\[dropped → ${DROPPED}\\]`));
    assert.match(todos, new RegExp(`Update the deck  \\[carried-over → ${CARRIED}\\]`));
    assert.match(todos, new RegExp(`Update the deck next sprint  \\[open\\]`));
    assert.match(todos, new RegExp(`Book the room  \\[resolved → ${LEGACY_NOTE}\\]`));
    assert.match(cli(root, ["list", "--type", "pending-decision"]), new RegExp(`Pick a vendor  \\[done → ${DECIDED}\\]`));
    assert.match(cli(root, ["recall", "send the quarterly readout", "--type", "todo"]), new RegExp(`status: done by ${DONE}`));

    // --- guards, each under the flag that named the id ---
    const add = (...extra: string[]) => ["add", "--type", "note", "--title", "Guard probe", "--date", "2026-01-12", "--body", "probe", ...extra];
    refused(root, add("--closes", "2026-01-01-no-such-entry"), /--closes: no entry with id '2026-01-01-no-such-entry'/);
    refused(root, add("--drops", LATE), /--drops: target '2026-02-01-later-todo' \(2026-02-01\) must not be newer/);
    refused(root, add("--replaces", MEMO), /--replaces: '2026-01-01-background-memo' is a note; only a todo or pending-decision can be settled/);
    refused(root, add("--closes", LATE, "--drops", LATE), /'2026-02-01-later-todo' cannot be in both closes and drops/);
    refused(root, ["add", "--update", DONE, "--title", "Readout sent", "--body", "Sent it.", "--closes", DONE], /--closes: '2026-01-10-readout-sent' cannot follow itself/);
    assert.ok(!run(root, ["list"]).stdout.includes("Guard probe"), "no refused capture was written");

    // --- --update merges outcomes, and refuses a second, different outcome for one item ---
    refused(root, ["add", "--update", DONE, "--title", "Readout sent", "--body", "Sent it.", "--drops", READOUT], /cannot be in both closes and drops/);
    cli(root, ["add", "--update", DECIDED, "--title", "Vendor A chosen", "--body", "Going with A; the readout went out with it.", "--closes", READOUT]);
    assert.deepEqual(frontmatter(root, DECIDED).closes, [VENDOR, READOUT]);
    assert.deepEqual(frontmatter(root, DECIDED).follows, [VENDOR, READOUT]);

    // --- unlink takes the stated outcome with the link ---
    cli(root, ["unlink", DROPPED, "--follows", OFFSITE]);
    const unlinked = frontmatter(root, DROPPED);
    assert.equal(unlinked.drops, undefined);
    assert.equal(unlinked.follows, undefined);
    assert.ok(openIds(root).includes(OFFSITE), "the dropped todo is open again");

    // --- entries written without the fields are untouched ---
    assert.deepEqual([readFileSync(fileOf(root, LEGACY), "utf8"), readFileSync(fileOf(root, LEGACY_NOTE), "utf8")], legacyBefore);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("hand-edited outcome fields: containment on copy, follows restored on update", { timeout: 300_000 }, () => {
  const root = mkdtempSync(join(tmpdir(), "pm-cli-outcomes-hand-"));
  try {
    seedStore(root, [
      { id: "2026-01-01-private-todo", date: "2026-01-01", type: "todo", title: "Private todo", body: "Only in the default graph." },
      { id: "2026-01-01-shared-anchor", date: "2026-01-01", type: "note", title: "Shared anchor", body: "Already shared.", graphs: ["default", "team-x"] },
      // `closes` without the matching `follows` — written by hand, not by the CLI.
      { id: "2026-01-05-closed-by-hand", date: "2026-01-05", type: "note", title: "Closed by hand", body: "Done.", closes: ["2026-01-01-private-todo"] },
    ]);
    runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`);

    const copy = run(root, ["copy", "2026-01-05-closed-by-hand", "--to", "team-x"]);
    assert.match(`${copy.stdout}${copy.stderr}`, /2026-01-01-private-todo/, "the copy names the private target it is blocked by");
    assert.ok(!existsSync(join(root, "memory-graphs", "team-x", "entries", "2026", "01", "2026-01-05-closed-by-hand.md")),
      "a closes-only reference to a private entry never reaches the shared graph");

    // Any update of the hand-edited entry writes the implied follows for the outcomes it keeps.
    cli(root, ["add", "--update", "2026-01-05-closed-by-hand", "--title", "Closed by hand", "--body", "Done, and noted."]);
    const fm = frontmatter(root, "2026-01-05-closed-by-hand");
    assert.deepEqual(fm.closes, ["2026-01-01-private-todo"]);
    assert.deepEqual(fm.follows, ["2026-01-01-private-todo"]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("unlink: removing an entry's last stated outcome reports what the type rule now settles", { timeout: 300_000 }, () => {
  const root = mkdtempSync(join(tmpdir(), "pm-cli-outcomes-unlink-"));
  try {
    seedStore(root, [
      { id: "2026-01-01-todo-a", date: "2026-01-01", type: "todo", title: "Todo A", body: "First." },
      { id: "2026-01-01-todo-b", date: "2026-01-01", type: "todo", title: "Todo B", body: "Second." },
      { id: "2026-01-05-note", date: "2026-01-05", type: "note", title: "Note", body: "A is done; B is related.",
        follows: ["2026-01-01-todo-a", "2026-01-01-todo-b"], closes: ["2026-01-01-todo-a"] },
    ]);
    runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`);
    assert.deepEqual(openIds(root), ["2026-01-01-todo-b"], "the stating note leaves its plain follows open");

    const out = cli(root, ["unlink", "2026-01-05-note", "--follows", "2026-01-01-todo-a"]);
    assert.match(out, /⚠ 2026-01-01-todo-b is now resolved by 2026-01-05-note \(was open\)/);
    assert.deepEqual(openIds(root), ["2026-01-01-todo-a"], "the warning matches what open now reports");

    const quiet = cli(root, ["unlink", "2026-01-05-note", "--follows", "2026-01-01-todo-b"]);
    assert.ok(!quiet.includes("⚠"), "the unlinked id itself reopening is expected, not a side effect");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("add --update: an item with a stated outcome is not retyped out of the open types", { timeout: 300_000 }, () => {
  const root = mkdtempSync(join(tmpdir(), "pm-cli-outcomes-retype-"));
  try {
    seedStore(root, [
      { id: "2026-01-01-todo", date: "2026-01-01", type: "todo", title: "Ship it", body: "Ship the release." },
      { id: "2026-01-05-shipped", date: "2026-01-05", type: "note", title: "Shipped", body: "Released.",
        follows: ["2026-01-01-todo"], closes: ["2026-01-01-todo"] },
    ]);
    runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`);
    refused(root, ["add", "--update", "2026-01-01-todo", "--type", "note", "--title", "Ship it", "--body", "Ship the release."],
      /--type note: 2026-01-01-todo has a stated outcome \(done by 2026-01-05-shipped\)/);
    assert.equal(frontmatter(root, "2026-01-01-todo").type, "todo", "the file was not rewritten");
    // Between the open types is fine: a stated outcome still has an open item to point at.
    cli(root, ["add", "--update", "2026-01-01-todo", "--type", "pending-decision", "--title", "Ship it", "--body", "Ship the release."]);
    assert.equal(frontmatter(root, "2026-01-01-todo").type, "pending-decision");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
