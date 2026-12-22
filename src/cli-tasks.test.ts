import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import matter from "gray-matter";
import { REPO, STORE_MOD, runInStore, seedStore, type SeedEntry } from "./test-store.js";

/** Env for every CLI call of one test: lets a scenario run against the legacy slot and the new-format one. */
let slotEnv: Record<string, string> = {};

function run(cwd: string, args: string[]): { status: number; stdout: string; stderr: string } {
  try {
    const stdout = execFileSync(process.execPath, ["--import", join(REPO, "node_modules", "tsx", "dist", "loader.mjs"), join(REPO, "src", "cli.ts"), ...args], {
      cwd,
      env: { ...process.env, MEMORY_EMBEDDINGS: "fake", MEMORY_QUIET: "1", ...slotEnv },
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

/** A command that must fail; returns its stderr. */
function refused(cwd: string, args: string[], pattern: RegExp): void {
  const r = run(cwd, args);
  assert.notEqual(r.status, 0, `${args.join(" ")} should have failed: ${r.stdout}`);
  assert.match(r.stderr, pattern);
}

const reindex = (root: string) => runInStore(root, `const s = await import(${STORE_MOD}); console.log(JSON.stringify(await s.syncIndex()));`);

const day = (offset: number) => {
  const d = new Date();
  d.setDate(d.getDate() + offset);
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};

const A = "2026-01-10-alpha";
const B = "2026-01-11-beta";
const C = "2026-01-12-gamma";
const D = "2026-01-13-delta";
const E = "2026-01-14-epsilon";
const F = "2026-01-15-zeta-private";
const N = "2026-01-16-a-note";

const ENTRIES: SeedEntry[] = [
  { id: A, date: "2026-01-10", type: "todo", title: "Alpha task", body: "Alpha body.", people: ["ana-levi"], tags: ["q1"], source_ids: ["slack:C1:1.1"] },
  { id: B, date: "2026-01-11", type: "todo", title: "Beta task", body: "Beta body.", people: ["ana-levi"] },
  { id: C, date: "2026-01-12", type: "todo", title: "Gamma task", body: "Gamma body." },
  { id: D, date: "2026-01-13", type: "pending-decision", title: "Delta question", body: "Delta body.", source_ids: ["slack:C2:2.2"], graphs: ["default", "team-x"] },
  { id: E, date: "2026-01-14", type: "todo", title: "Epsilon task", body: "Epsilon body.", graphs: ["default", "team-x"] },
  { id: F, date: "2026-01-15", type: "todo", title: "Zeta private task", body: "Zeta body." },
  { id: N, date: "2026-01-16", type: "note", title: "Just a note", body: "Note body." },
];

function setup(prefix: string): string {
  const root = mkdtempSync(join(tmpdir(), prefix));
  seedStore(root, ENTRIES);
  reindex(root);
  return root;
}

const home = (root: string, id: string) => {
  const [y, m] = id.split("-");
  return join(root, "memory", "entries", y!, m!, `${id}.md`);
};
const shared = (root: string, id: string) => {
  const [y, m] = id.split("-");
  return join(root, "memory-graphs", "team-x", "entries", y!, m!, `${id}.md`);
};
const fm = (path: string) => matter(readFileSync(path, "utf8")).data as Record<string, unknown>;

type Row = { id: string; priority?: number; due?: string; overdue?: boolean; defer_until?: string; blocked?: boolean; deferred?: boolean; blocked_by?: string[]; parent?: string; held_by?: { id: string; reason: string } };
const open = (root: string, ...args: string[]) => (JSON.parse(cli(root, ["open", ...args, "--format", "json"])) as { items: Row[] }).items;
const ready = (root: string, ...args: string[]) =>
  JSON.parse(cli(root, ["ready", ...args, "--format", "json"])) as { items: Row[]; cycles: string[][] };
const ids = (rows: Row[]) => rows.map((r) => r.id);

test("tasks: priority / defer / delegate set, unchanged, clear, and refusal", { timeout: 300_000 }, () => {
  const root = setup("pm-cli-tasks-setters-");
  try {
    // priority: set (every graph copy), unchanged, replace, clear
    assert.match(cli(root, ["priority", D, "1"]), /priority P1/);
    assert.equal(fm(home(root, D)).priority, 1);
    assert.equal(fm(shared(root, D)).priority, 1);
    assert.match(cli(root, ["priority", D, "1"]), /unchanged/);
    cli(root, ["priority", D, "0"]); // 0 is a real value, not "unset"
    assert.equal(fm(home(root, D)).priority, 0);
    assert.match(cli(root, ["priority", D, "none"]), /priority cleared/);
    assert.equal("priority" in fm(home(root, D)), false);
    assert.equal("priority" in fm(shared(root, D)), false);
    assert.match(cli(root, ["priority", D, "none"]), /unchanged/);
    refused(root, ["priority", D, "5"], /--?0-4|0-4/);
    refused(root, ["priority", D, "high"], /0-4/);
    refused(root, ["priority", N, "2"], /only todo \/ pending-decision/);
    refused(root, ["priority", "no-such-id", "2"], /no entry/);

    // defer
    const future = day(10);
    assert.match(cli(root, ["defer", A, future]), new RegExp(`deferred until ${future}`));
    assert.equal(fm(home(root, A)).defer_until, future);
    assert.match(cli(root, ["defer", A, future]), /unchanged/);
    assert.match(cli(root, ["defer", A, "none"]), /deferral cleared/);
    assert.equal("defer_until" in fm(home(root, A)), false);
    refused(root, ["defer", A, "2026-02-30"], /real YYYY-MM-DD/);
    refused(root, ["defer", N, future], /only todo \/ pending-decision/);

    // delegate
    assert.match(cli(root, ["delegate", A, "ana-levi"]), /delegated to ana-levi/);
    assert.equal(fm(home(root, A)).delegated_to, "ana-levi");
    assert.match(cli(root, ["delegate", A, "ana-levi"]), /unchanged/);
    assert.match(cli(root, ["delegate", A, "none"]), /delegation cleared/);
    assert.equal("delegated_to" in fm(home(root, A)), false);
    refused(root, ["delegate", N, "someone"], /only todo \/ pending-decision/);

    // Clearing works on any type: a stale value on a note (hand edit) can be removed.
    const data = fm(home(root, N));
    writeFileSync(home(root, N), matter.stringify("Note body.\n", { ...data, priority: 3 }), "utf8");
    reindex(root);
    assert.match(cli(root, ["priority", N, "none"]), /priority cleared/);
    assert.equal("priority" in fm(home(root, N)), false);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("tasks: link --blocked-by / --parent guards, unlink, containment", { timeout: 300_000 }, () => {
  const root = setup("pm-cli-tasks-links-");
  try {
    // blocked_by: set, merge, unchanged
    assert.match(cli(root, ["link", A, "--blocked-by", B]), /blocked by beta|blocked by 2026-01-11-beta/);
    assert.deepEqual(fm(home(root, A)).blocked_by, [B]);
    cli(root, ["link", A, "--blocked-by", `${B},${C}`]);
    assert.deepEqual(fm(home(root, A)).blocked_by, [B, C]);
    assert.match(cli(root, ["link", A, "--blocked-by", B]), /unchanged/);

    // refusals
    refused(root, ["link", B, "--blocked-by", A], /cycle/); // A waits on B already
    refused(root, ["link", A, "--blocked-by", A], /its own blocker/);
    refused(root, ["link", A, "--blocked-by", N], /must be a todo \/ pending-decision/);
    refused(root, ["link", A, "--blocked-by", "no-such-id"], /does not exist/);
    refused(root, ["link", N, "--blocked-by", A], /only todo \/ pending-decision/);
    refused(root, ["link", N, "--parent", A], /only todo \/ pending-decision/);
    refused(root, ["link", A, "--follows", B, "--blocked-by", C], /one at a time/);
    assert.deepEqual(fm(home(root, B)).blocked_by, undefined);

    // a closed target is refused
    cli(root, ["add", "--type", "decision", "--title", "Gamma settled", "--date", "2026-01-20", "--follows", C, "--body", "Done."]);
    refused(root, ["link", B, "--blocked-by", C], /already closed/);

    // parent: set, replace, cycle, unlink
    assert.match(cli(root, ["link", B, "--parent", F]), /under/);
    assert.equal(fm(home(root, B)).parent, F);
    assert.match(cli(root, ["link", B, "--parent", F]), /unchanged/);
    refused(root, ["link", F, "--parent", B], /cycle/);
    refused(root, ["link", F, "--parent", F], /own parent/);
    refused(root, ["link", F, "--parent", `${A},${B}`], /exactly one/);
    // a parent loop through blocked_by is caught too: A waits on B (blocked_by); making A the parent of B would loop
    refused(root, ["link", B, "--parent", A], /cycle/);
    cli(root, ["link", B, "--parent", D]); // replaces
    assert.equal(fm(home(root, B)).parent, D);
    assert.match(cli(root, ["unlink", B, "--parent"]), /no parent/);
    assert.equal("parent" in fm(home(root, B)), false);
    refused(root, ["unlink", B, "--parent"], /has no parent/);

    // unlink blocked_by
    refused(root, ["unlink", A, "--blocked-by", F], /not blocked by/);
    assert.match(cli(root, ["unlink", A, "--blocked-by", B]), /still blocked by 2026-01-12-gamma/);
    cli(root, ["unlink", A, "--blocked-by", C]);
    assert.equal("blocked_by" in fm(home(root, A)), false);

    // containment: a team-x member may only reference fellow members
    refused(root, ["link", E, "--blocked-by", F], /not: .*zeta-private|self-contained|not members|references entries that are not/);
    refused(root, ["link", E, "--parent", F], /references entries that are not/);
    assert.equal("blocked_by" in fm(shared(root, E)), false);
    cli(root, ["link", E, "--blocked-by", D]);
    assert.deepEqual(fm(home(root, E)).blocked_by, [D]);
    assert.deepEqual(fm(shared(root, E)).blocked_by, [D]);
    // copying an entry whose blocker is private-only into a shared graph is blocked (referencedIds covers blocked_by)
    cli(root, ["link", A, "--blocked-by", F]);
    refused(root, ["copy", A, "--to", "team-x"], /not in team-x|not members|reference|self-contained/i);
    cli(root, ["unlink", A, "--blocked-by", F]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("tasks: ready ordering and filtering, blockers closing, parent hold, cycles", { timeout: 300_000 }, () => {
  const root = setup("pm-cli-tasks-ready-");
  try {
    cli(root, ["priority", B, "0"]);
    cli(root, ["priority", A, "2"]);
    cli(root, ["priority", F, "4"]);
    cli(root, ["due", C, day(-3)]); // overdue, no priority: still first
    cli(root, ["defer", D, day(30)]);
    cli(root, ["link", E, "--blocked-by", D]);

    let r = ready(root);
    // C (overdue) → B (P0) → A (P2) → F (P4); D deferred, E blocked by D.
    assert.deepEqual(ids(r.items), [C, B, A, F]);
    assert.deepEqual(r.cycles, []);
    assert.equal(r.items[0]!.overdue, true);
    assert.equal(r.items[1]!.priority, 0);
    // text rows: P<n> or P–, overdue marker
    const text = cli(root, ["ready"]);
    assert.match(text, /P0\s+Beta task/);
    assert.match(text, /P–\s+Gamma task\s+⚠ overdue/);

    // filters narrow the list
    assert.deepEqual(ids(ready(root, "--person", "ana-levi").items), [B, A]);
    assert.deepEqual(ids(ready(root, "--tag", "q1").items), [A]);
    assert.deepEqual(ids(ready(root, "--team", "no-such-team").items), []);
    assert.deepEqual(ids(ready(root, "--limit", "2").items), [C, B]);
    assert.deepEqual(ids(ready(root, "--graph", "team-x").items), []); // D deferred, E blocked

    // open: deferred hidden by default, blocked shown with a marker
    let o = open(root);
    assert.equal(ids(o).includes(D), false);
    assert.equal(o.find((x) => x.id === E)?.blocked, true);
    assert.deepEqual(o.find((x) => x.id === E)?.blocked_by, [D]);
    assert.equal(o.find((x) => x.id === B)?.priority, 0);
    assert.match(cli(root, ["open"]), /⛔ blocked/);
    assert.match(cli(root, ["open"]), /P0/);
    assert.deepEqual(ids(open(root, "--deferred")), [D]);
    assert.equal(open(root, "--deferred")[0]!.defer_until, day(30));
    assert.match(cli(root, ["open", "--deferred"]), new RegExp(`⏸ until ${day(30)}`));
    assert.ok(ids(open(root, "--include-deferred")).includes(D));
    assert.deepEqual(ids(open(root, "--priority", "0")), [B]);

    // a lookup by source prefix or phrasing ALWAYS finds a deferred item (skills settle by source id unattended)
    assert.deepEqual(ids(open(root, "--source", "slack:C2:2.2")), [D]);
    assert.equal(open(root, "--source", "slack:C2:2.2")[0]!.defer_until, day(30));
    assert.ok(ids(open(root, "Delta question")).includes(D));

    // a child of a deferred parent is held (hidden by default, not ready); the parent is not held by its child
    cli(root, ["link", F, "--parent", A]); // F under A: A is ready, so F stays ready
    assert.ok(ids(ready(root).items).includes(F));
    cli(root, ["link", C, "--parent", D]); // C under deferred D
    r = ready(root);
    assert.equal(ids(r.items).includes(C), false);
    o = open(root);
    assert.equal(ids(o).includes(C), false, "child of a deferred parent is hidden like Beads");
    const held = open(root, "--include-deferred").find((x) => x.id === C)!;
    assert.deepEqual(held.held_by, { id: D, reason: "deferred" });
    assert.equal(held.deferred, true, "held by a deferred parent: deferred, not blocked");
    assert.equal(held.blocked, undefined);
    assert.ok(ids(open(root, "--deferred")).includes(C));
    assert.match(cli(root, ["open", "--include-deferred"]), /via parent 2026-01-13-delta/);
    cli(root, ["unlink", C, "--parent"]);

    // closing the blocker makes the dependant ready without touching it
    cli(root, ["add", "--type", "decision", "--title", "Delta settled", "--date", "2026-01-21", "--follows", D, "--body", "Done."]);
    r = ready(root);
    assert.equal(ids(r.items).includes(D), false);
    assert.equal(ids(r.items).includes(E), true);
    assert.equal(open(root).find((x) => x.id === E)?.blocked, undefined);

    // a hand-made loop is reported, and its members never show as ready
    for (const [id, dep] of [[B, C], [C, B]] as const) {
      writeFileSync(home(root, id), matter.stringify(`${id} body.\n`, { ...fm(home(root, id)), blocked_by: [dep] }), "utf8");
    }
    reindex(root);
    r = ready(root);
    assert.deepEqual(r.cycles, [[B, C].sort()]);
    assert.equal(ids(r.items).includes(B) || ids(r.items).includes(C), false);
    assert.match(cli(root, ["ready"]), new RegExp(`⚠ cycle: ${[B, C].sort().join(" ↔ ")} \\(these wait on each other; unlink one\\)`));
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("tasks: add flags, --update carries the task fields like due, retype drops them", { timeout: 300_000 }, () => {
  const root = setup("pm-cli-tasks-add-");
  try {
    const future = day(14);
    const NEW = "2026-02-01-carried";
    cli(root, ["add", "--type", "todo", "--id", NEW, "--date", "2026-02-01", "--title", "Carried item", "--priority", "1",
      "--defer-until", future, "--due", day(20), "--body", "Original body."]);
    assert.equal(fm(home(root, NEW)).priority, 1);
    assert.equal(fm(home(root, NEW)).defer_until, future);

    // explicit flags on a non-open type are refused, and so are bad values
    const base = ["add", "--type", "note", "--title", "Probe", "--date", "2026-02-02", "--body", "p"];
    refused(root, [...base, "--priority", "2"], /--priority applies only to todo/);
    refused(root, [...base, "--defer-until", future], /--defer-until applies only to todo/);
    refused(root, ["add", "--type", "todo", "--title", "Probe", "--body", "p", "--priority", "9"], /--priority must be/);
    refused(root, ["add", "--type", "todo", "--title", "Probe", "--body", "p", "--defer-until", "2026-13-01"], /real YYYY-MM-DD/);

    // set the remaining fields, then refresh in place: everything is inherited
    cli(root, ["delegate", NEW, "ana-levi"]);
    cli(root, ["link", NEW, "--blocked-by", B]);
    cli(root, ["link", NEW, "--parent", F]);
    cli(root, ["add", "--update", NEW, "--type", "todo", "--title", "Carried item (refreshed)", "--body", "New body."]);
    let f = fm(home(root, NEW));
    assert.equal(f.title, "Carried item (refreshed)");
    assert.equal(f.priority, 1);
    assert.equal(f.defer_until, future);
    assert.equal(f.due, day(20));
    assert.deepEqual(f.blocked_by, [B]);
    assert.equal(f.parent, F);
    assert.equal(f.delegated_to, "ana-levi");

    // an explicit flag overrides the inherited value (0 included)
    cli(root, ["add", "--update", NEW, "--type", "todo", "--title", "Carried item (refreshed)", "--body", "New body.", "--priority", "0"]);
    f = fm(home(root, NEW));
    assert.equal(f.priority, 0);
    assert.equal(f.defer_until, future);

    // retype out of the open types (the item is settled first): the fields are dropped, like due
    cli(root, ["add", "--type", "decision", "--title", "Carried settled", "--date", "2026-02-10", "--follows", NEW, "--body", "Done."]);
    cli(root, ["add", "--update", NEW, "--type", "note", "--title", "Carried item (now a note)", "--body", "Just a note."]);
    f = fm(home(root, NEW));
    assert.equal(f.type, "note");
    for (const k of ["priority", "defer_until", "due", "blocked_by", "parent", "delegated_to"]) {
      assert.equal(k in f, false, `${k} should be dropped on retype`);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

/** Each scenario below runs against the legacy slot and a built new-format one: both catalogs answer `referrers`. */
for (const slot of ["legacy", "next"] as const) {
  const withSlot = (prefix: string, fn: (root: string) => void) => {
    const root = setup(`${prefix}${slot}-`);
    slotEnv = { MEMORY_INDEX_SLOT: slot };
    try {
      if (slot === "next") cli(root, ["index", "--build", "next"]);
      fn(root);
    } finally {
      slotEnv = {};
      rmSync(root, { recursive: true, force: true });
    }
  };

  test(`tasks [${slot}]: move out of a shared graph is refused while a member's blocked_by / parent names the entry`, { timeout: 300_000 }, () => {
    withSlot("pm-cli-tasks-move-", (root) => {
      cli(root, ["link", E, "--blocked-by", D]);
      const blocked = run(root, ["move", D, "--to", "default"]);
      assert.notEqual(blocked.status, 0, "move must be refused");
      assert.match(blocked.stderr, new RegExp(`still reference it: ${E}`));
      assert.equal(readFileSync(shared(root, D), "utf8").length > 0, true, "D keeps its team-x copy");
      assert.deepEqual(fm(shared(root, E)).blocked_by, [D]);
      // the entry is not stranded: the member can still be refreshed
      cli(root, ["add", "--update", E, "--title", "Epsilon task", "--body", "Epsilon body, refreshed."]);

      // the same for a parent link
      cli(root, ["unlink", E, "--blocked-by", D]);
      cli(root, ["link", E, "--parent", D]);
      refused(root, ["move", D, "--to", "default"], new RegExp(`still reference it: ${E}`));
      cli(root, ["unlink", E, "--parent"]);
      assert.match(cli(root, ["move", D, "--to", "default"]), /moved/);
    });
  });

  test(`tasks [${slot}]: promote candidates and the review queue see blocked_by / parent`, { timeout: 300_000 }, () => {
    withSlot("pm-cli-tasks-promote-", (root) => {
      cli(root, ["link", A, "--blocked-by", F]);
      cli(root, ["link", B, "--parent", F]);
      const text = cli(root, ["promote", "candidates", "--to", "team-x"]);
      assert.match(text, new RegExp(`${A}.*blocked by non-member refs: ${F}`));
      assert.match(text, new RegExp(`${B}.*blocked by non-member refs: ${F}`));
      cli(root, ["queue", "add", A, "--to", "team-x", "--reason", "test"]);
      const rows = JSON.parse(cli(root, ["queue", "list", "--graph", "team-x", "--state", "blocked", "--json"])) as { items: { id: string }[] };
      assert.deepEqual(rows.items.map((i) => i.id), [A]);
    });
  });

  test(`tasks [${slot}]: remove warns about blocked_by / parent dependants; a dangling id is never published`, { timeout: 300_000 }, () => {
    withSlot("pm-cli-tasks-remove-", (root) => {
      cli(root, ["link", A, "--blocked-by", F]);
      cli(root, ["link", B, "--parent", F]);
      const removed = cli(root, ["remove", F]);
      assert.match(removed, new RegExp(`${F} is named by blocked_by / parent of: ${A}, ${B}`));

      // copy / move of A into a shared graph would publish the id of the removed private entry
      const copy = run(root, ["copy", A, "--to", "team-x"]);
      assert.notEqual(copy.status, 0);
      assert.match(copy.stderr, new RegExp(`no longer exist: ${F}`));
      assert.match(copy.stderr, /unlink .* --blocked-by/);
      assert.equal(existsSync(shared(root, A)), false, "nothing was published");
      refused(root, ["copy", B, "--to", "team-x"], new RegExp(`no longer exist: ${F}`));
      refused(root, ["move", A, "--to", "team-x"], new RegExp(`no longer exist: ${F}`));
      assert.equal(existsSync(shared(root, A)), false);

      // unlinking clears the way
      cli(root, ["unlink", A, "--blocked-by", F]);
      assert.match(cli(root, ["copy", A, "--to", "team-x"]), /copied/);
      assert.equal("blocked_by" in fm(shared(root, A)), false);
    });
  });

  test(`tasks [${slot}]: an existing shared member whose blocker was removed cannot be refreshed until unlinked`, { timeout: 300_000 }, () => {
    withSlot("pm-cli-tasks-dangling-add-", (root) => {
      cli(root, ["link", E, "--blocked-by", D]);
      assert.match(cli(root, ["remove", D]), new RegExp(`${D} is named by blocked_by / parent of: ${E}`));
      const r = run(root, ["add", "--update", E, "--title", "Epsilon task", "--body", "Epsilon body, refreshed."]);
      assert.notEqual(r.status, 0);
      assert.match(r.stderr, new RegExp(`no longer exist: ${D}`));
      assert.match(r.stderr, /unlink/);
      assert.equal(readFileSync(shared(root, E), "utf8").includes("refreshed"), false);
      cli(root, ["unlink", E, "--blocked-by", D]);
      cli(root, ["add", "--update", E, "--title", "Epsilon task", "--body", "Epsilon body, refreshed."]);
      assert.match(readFileSync(shared(root, E), "utf8"), /refreshed/);
    });
  });
}

test("tasks: link --blocked-by / --parent on an already closed item is refused; setters still work", { timeout: 300_000 }, () => {
  const root = setup("pm-cli-tasks-closed-");
  try {
    cli(root, ["add", "--type", "decision", "--title", "Gamma settled", "--date", "2026-01-20", "--follows", C, "--body", "Done."]);
    refused(root, ["link", C, "--blocked-by", B], /already closed — only open todo \/ pending-decision items take blocked_by/);
    refused(root, ["link", C, "--parent", B], /already closed — only open todo \/ pending-decision items take parent/);
    assert.equal("blocked_by" in fm(home(root, C)), false);
    // setters stay allowed on a closed item, like due
    assert.match(cli(root, ["priority", C, "1"]), /priority P1/);
    assert.match(cli(root, ["defer", C, day(5)]), /deferred until/);
    assert.match(cli(root, ["delegate", C, "ana-levi"]), /delegated to/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("tasks: open / ready rows say blocked only for a real blocker, deferred for a deferred parent", { timeout: 300_000 }, () => {
  const root = setup("pm-cli-tasks-rowflags-");
  try {
    cli(root, ["defer", A, day(30)]);
    cli(root, ["link", B, "--parent", A]); // held by a deferred parent
    cli(root, ["link", C, "--blocked-by", D]); // own open blocker
    const rows = open(root, "--include-deferred");
    const b = rows.find((r) => r.id === B)!;
    assert.deepEqual(b.held_by, { id: A, reason: "deferred" });
    assert.equal(b.deferred, true);
    assert.equal(b.blocked, undefined);
    const c = rows.find((r) => r.id === C)!;
    assert.equal(c.blocked, true);
    assert.equal(c.deferred, undefined);
    // a child of a blocked parent is blocked
    cli(root, ["link", F, "--parent", C]);
    const f = open(root).find((r) => r.id === F)!;
    assert.deepEqual(f.held_by, { id: C, reason: "blocked" });
    assert.equal(f.blocked, true);
    // text output is unchanged
    const text = cli(root, ["open", "--include-deferred"]);
    assert.match(text, /⏸ via parent 2026-01-10-alpha/);
    assert.match(text, /⛔ via parent 2026-01-12-gamma/);
    assert.match(text, /⛔ blocked/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
