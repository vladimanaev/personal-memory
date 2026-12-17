import { test } from "node:test";
import assert from "node:assert/strict";
import type { MemoryEntry } from "./schema.js";
import { assertOneOutcome, buildChainIndex, chainAncestry, entryStatus, linkRelation, linkTargets, relationOf, resolutionFor, validateFollowsTargets, validateOutcomeTargets } from "./chains.js";

function entry(partial: Partial<MemoryEntry> & Pick<MemoryEntry, "id" | "date" | "type">): MemoryEntry {
  return {
    title: partial.id,
    people: [],
    teams: [],
    tags: [],
    body: "",
    path: `/entries/${partial.id}.md`,
    graph: "default",
    ...partial,
  } as MemoryEntry;
}

test("no follows anywhere → empty index", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-a", date: "2026-01-01", type: "note" }),
    entry({ id: "2026-02-01-b", date: "2026-02-01", type: "decision" }),
  ]);
  assert.equal(idx.size, 0);
});

test("linear chain: note → pending-decision → decision", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-note", date: "2026-01-01", type: "note" }),
    entry({ id: "2026-02-01-pending", date: "2026-02-01", type: "pending-decision", follows: ["2026-01-01-note"] }),
    entry({ id: "2026-03-01-decision", date: "2026-03-01", type: "decision", follows: ["2026-02-01-pending"] }),
  ]);

  const note = idx.get("2026-01-01-note")!;
  assert.deepEqual(note.next, ["2026-02-01-pending"]);
  assert.equal(note.latest.id, "2026-03-01-decision");
  assert.equal(note.status, undefined); // notes carry no status

  const pending = idx.get("2026-02-01-pending")!;
  assert.deepEqual(pending.prev, ["2026-01-01-note"]);
  assert.equal(pending.status, "resolved");
  assert.equal(pending.resolvedBy, "2026-03-01-decision");
  assert.equal(pending.latest.id, "2026-03-01-decision");

  const decision = idx.get("2026-03-01-decision")!;
  assert.equal(decision.latest.id, "2026-03-01-decision");
  assert.equal(decision.status, undefined);
});

test("open pending-decision with no descendants stays open", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-note", date: "2026-01-01", type: "note" }),
    entry({ id: "2026-02-01-pending", date: "2026-02-01", type: "pending-decision", follows: ["2026-01-01-note"] }),
  ]);
  const pending = idx.get("2026-02-01-pending")!;
  assert.equal(pending.status, "open");
  assert.equal(pending.resolvedBy, undefined);
  assert.equal(pending.latest.id, "2026-02-01-pending");
});

test("multi-parent: one decision resolves two pending items", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-p1", date: "2026-01-01", type: "pending-decision" }),
    entry({ id: "2026-01-02-p2", date: "2026-01-02", type: "todo" }),
    entry({ id: "2026-02-01-d", date: "2026-02-01", type: "decision", follows: ["2026-01-01-p1", "2026-01-02-p2"] }),
  ]);
  assert.equal(idx.get("2026-01-01-p1")!.resolvedBy, "2026-02-01-d");
  assert.equal(idx.get("2026-01-02-p2")!.resolvedBy, "2026-02-01-d");
  assert.equal(idx.get("2026-01-02-p2")!.status, "resolved");
  assert.deepEqual(idx.get("2026-02-01-d")!.prev.sort(), ["2026-01-01-p1", "2026-01-02-p2"]);
});

test("resolvedBy is the direct closer, not a later entry that only follows the closer", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-pending", date: "2026-01-01", type: "pending-decision" }),
    entry({ id: "2026-02-01-note", date: "2026-02-01", type: "note", follows: ["2026-01-01-pending"] }),
    entry({ id: "2026-03-01-decision", date: "2026-03-01", type: "decision", follows: ["2026-02-01-note"] }),
  ]);
  assert.equal(idx.get("2026-01-01-pending")!.resolvedBy, "2026-02-01-note");
});

test("resolvedBy prefers a direct decision over a newer direct note", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-pending", date: "2026-01-01", type: "pending-decision" }),
    entry({ id: "2026-02-01-decision", date: "2026-02-01", type: "decision", follows: ["2026-01-01-pending"] }),
    entry({ id: "2026-03-01-note", date: "2026-03-01", type: "note", follows: ["2026-01-01-pending"] }),
  ]);
  assert.equal(idx.get("2026-01-01-pending")!.resolvedBy, "2026-02-01-decision");
});

test("open item followed only by notes: resolved by latest descendant", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-02-01-note", date: "2026-02-01", type: "note", follows: ["2026-01-01-todo"] }),
  ]);
  const todo = idx.get("2026-01-01-todo")!;
  assert.equal(todo.status, "resolved");
  assert.equal(todo.resolvedBy, "2026-02-01-note");
});

test("same-day chain resolves by topology, not date", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-05-05-pending", date: "2026-05-05", type: "pending-decision" }),
    entry({ id: "2026-05-05-decision", date: "2026-05-05", type: "decision", follows: ["2026-05-05-pending"] }),
  ]);
  const pending = idx.get("2026-05-05-pending")!;
  assert.equal(pending.status, "resolved");
  assert.equal(pending.resolvedBy, "2026-05-05-decision");
  assert.equal(pending.latest.id, "2026-05-05-decision");
});

test("latest uses updated when newer than date", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-a", date: "2026-01-01", type: "note", updated: "2026-06-01" }),
    entry({ id: "2026-03-01-b", date: "2026-03-01", type: "note", follows: ["2026-01-01-a"] }),
  ]);
  // a was refreshed (2026-06-01) after b's date → a is the latest state
  assert.equal(idx.get("2026-03-01-b")!.latest.id, "2026-01-01-a");
});

test("dangling follows target is filtered from prev and reported", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-02-01-b", date: "2026-02-01", type: "note", follows: ["2026-01-01-gone", "2026-01-15-real"] }),
    entry({ id: "2026-01-15-real", date: "2026-01-15", type: "note" }),
  ]);
  const b = idx.get("2026-02-01-b")!;
  assert.deepEqual(b.prev, ["2026-01-15-real"]);
  assert.deepEqual(b.dangling, ["2026-01-01-gone"]);
});

test("hand-built cycle terminates and still answers", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-a", date: "2026-01-01", type: "pending-decision", follows: ["2026-02-01-b"] }),
    entry({ id: "2026-02-01-b", date: "2026-02-01", type: "decision", follows: ["2026-01-01-a"] }),
  ]);
  const a = idx.get("2026-01-01-a")!;
  assert.equal(a.status, "resolved");
  assert.equal(a.resolvedBy, "2026-02-01-b");
  assert.equal(a.latest.id, "2026-02-01-b");
});

test("cross-year chain links normally", () => {
  const idx = buildChainIndex([
    entry({ id: "2025-12-20-pending", date: "2025-12-20", type: "pending-decision" }),
    entry({ id: "2026-01-05-decision", date: "2026-01-05", type: "decision", follows: ["2025-12-20-pending"] }),
  ]);
  assert.equal(idx.get("2025-12-20-pending")!.resolvedBy, "2026-01-05-decision");
});

test("summary in a chain never gets a status, and does not settle what it follows", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-pending", date: "2026-01-01", type: "pending-decision" }),
    entry({ id: "2026-02-01-summary", date: "2026-02-01", type: "summary", follows: ["2026-01-01-pending"] }),
  ]);
  assert.equal(idx.get("2026-02-01-summary")!.status, undefined);
  assert.equal(idx.get("2026-01-01-pending")!.status, "open");
  assert.equal(idx.get("2026-01-01-pending")!.resolvedBy, undefined);
});

// --- status: only a direct superseding follower settles an open item ---------

test("todo followed only by a meeting stays open", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-02-01-meeting", date: "2026-02-01", type: "meeting", follows: ["2026-01-01-todo"] }),
  ]);
  const todo = idx.get("2026-01-01-todo")!;
  assert.equal(todo.status, "open");
  assert.equal(todo.resolvedBy, undefined);
  assert.equal(todo.superseded, false);
});

test("todo followed only by a pending decision stays open", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-02-01-pending", date: "2026-02-01", type: "pending-decision", follows: ["2026-01-01-todo"] }),
  ]);
  assert.equal(idx.get("2026-01-01-todo")!.status, "open");
  assert.equal(idx.get("2026-02-01-pending")!.status, "open");
});

test("a decision reached only through a meeting does not settle the todo", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-02-01-meeting", date: "2026-02-01", type: "meeting", follows: ["2026-01-01-todo"] }),
    entry({ id: "2026-02-01-decision", date: "2026-02-01", type: "decision", follows: ["2026-02-01-meeting"] }),
  ]);
  assert.equal(idx.get("2026-01-01-todo")!.status, "open");
  assert.equal(idx.get("2026-01-01-todo")!.resolvedBy, undefined);
});

test("a meeting that closes one of two sibling todos resolves only that one", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo-a", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-01-01-todo-b", date: "2026-01-01", type: "todo" }),
    entry({
      id: "2026-02-01-meeting",
      date: "2026-02-01",
      type: "meeting",
      follows: ["2026-01-01-todo-a", "2026-01-01-todo-b"],
    }),
    entry({
      id: "2026-02-01-done-a",
      date: "2026-02-01",
      type: "note",
      follows: ["2026-02-01-meeting", "2026-01-01-todo-a"],
    }),
  ]);
  const a = idx.get("2026-01-01-todo-a")!;
  assert.equal(a.status, "resolved");
  assert.equal(a.resolvedBy, "2026-02-01-done-a");
  const b = idx.get("2026-01-01-todo-b")!;
  assert.equal(b.status, "open");
  assert.equal(b.resolvedBy, undefined);
});

test("a todo following a todo supersedes and resolves it", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-02-01-todo", date: "2026-02-01", type: "todo", follows: ["2026-01-01-todo"] }),
  ]);
  const old = idx.get("2026-01-01-todo")!;
  assert.equal(old.superseded, true);
  assert.equal(old.status, "resolved");
  assert.equal(old.resolvedBy, "2026-02-01-todo");
  assert.equal(idx.get("2026-02-01-todo")!.status, "open");
});

test("a decision directly following a todo resolves it", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-02-01-decision", date: "2026-02-01", type: "decision", follows: ["2026-01-01-todo"] }),
  ]);
  assert.equal(idx.get("2026-01-01-todo")!.status, "resolved");
  assert.equal(idx.get("2026-01-01-todo")!.resolvedBy, "2026-02-01-decision");
});

test("an event directly following a todo resolves it", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-02-01-event", date: "2026-02-01", type: "event", follows: ["2026-01-01-todo"] }),
  ]);
  const todo = idx.get("2026-01-01-todo")!;
  assert.equal(todo.superseded, true);
  assert.equal(todo.status, "resolved");
  assert.equal(todo.resolvedBy, "2026-02-01-event");
});

test("an achievement directly following a pending decision resolves it", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-pending", date: "2026-01-01", type: "pending-decision" }),
    entry({ id: "2026-02-01-win", date: "2026-02-01", type: "achievement", follows: ["2026-01-01-pending"] }),
  ]);
  assert.equal(idx.get("2026-01-01-pending")!.status, "resolved");
  assert.equal(idx.get("2026-01-01-pending")!.resolvedBy, "2026-02-01-win");
});

test("an event reached only through a meeting does not settle the todo", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-02-01-meeting", date: "2026-02-01", type: "meeting", follows: ["2026-01-01-todo"] }),
    entry({ id: "2026-02-01-event", date: "2026-02-01", type: "event", follows: ["2026-02-01-meeting"] }),
  ]);
  assert.equal(idx.get("2026-01-01-todo")!.status, "open");
  assert.equal(idx.get("2026-01-01-todo")!.resolvedBy, undefined);
});

// Documented current behaviour, not a settled rule: a pending decision raised
// from a todo extends it, so the decision that settles the pending item does
// not reach the todo. Whether it should is an open question on the PR.
test("documented current behaviour: todo → pending-decision → decision leaves the todo open", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-todo", date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-02-01-pending", date: "2026-02-01", type: "pending-decision", follows: ["2026-01-01-todo"] }),
    entry({ id: "2026-03-01-decision", date: "2026-03-01", type: "decision", follows: ["2026-02-01-pending"] }),
  ]);
  assert.equal(idx.get("2026-02-01-pending")!.status, "resolved");
  assert.equal(idx.get("2026-01-01-todo")!.status, "open");
  assert.equal(idx.get("2026-01-01-todo")!.resolvedBy, undefined);
});

test("entryStatus: unlinked pending-decision is open; notes have no status", () => {
  const pending = entry({ id: "2026-03-01-lonely", date: "2026-03-01", type: "pending-decision" });
  const note = entry({ id: "2026-03-02-note", date: "2026-03-02", type: "note" });
  const idx = buildChainIndex([pending, note]);
  assert.deepEqual(entryStatus(pending, idx), { status: "open" });
  assert.equal(entryStatus(note, idx), undefined);
});

test("entryStatus: chained pending-decision reports resolver", () => {
  const pending = entry({ id: "2026-01-01-p", date: "2026-01-01", type: "pending-decision" });
  const decision = entry({ id: "2026-02-01-d", date: "2026-02-01", type: "decision", follows: ["2026-01-01-p"] });
  const idx = buildChainIndex([pending, decision]);
  assert.deepEqual(entryStatus(pending, idx), { status: "resolved", resolvedBy: "2026-02-01-d" });
});

test("validateFollowsTargets: accepts a valid earlier target", () => {
  const entries = [
    entry({ id: "2026-01-01-pending", date: "2026-01-01", type: "pending-decision" }),
  ];
  validateFollowsTargets(entries, { id: "2026-02-01-decision", date: "2026-02-01" }, ["2026-01-01-pending"]);
});

test("validateFollowsTargets: same-day target is allowed", () => {
  const entries = [entry({ id: "2026-05-05-pending", date: "2026-05-05", type: "pending-decision" })];
  validateFollowsTargets(entries, { id: "2026-05-05-decision", date: "2026-05-05" }, ["2026-05-05-pending"]);
});

test("validateFollowsTargets: unknown target rejected", () => {
  assert.throws(
    () => validateFollowsTargets([], { id: "2026-02-01-a", date: "2026-02-01" }, ["2026-01-01-gone"]),
    /no entry with id '2026-01-01-gone'/,
  );
});

test("validateFollowsTargets: self-link rejected", () => {
  const entries = [entry({ id: "2026-01-01-a", date: "2026-01-01", type: "note" })];
  assert.throws(
    () => validateFollowsTargets(entries, { id: "2026-01-01-a", date: "2026-01-01" }, ["2026-01-01-a"]),
    /itself/,
  );
});

test("validateFollowsTargets: later-dated target rejected", () => {
  const entries = [entry({ id: "2026-03-01-future", date: "2026-03-01", type: "note" })];
  assert.throws(
    () => validateFollowsTargets(entries, { id: "2026-02-01-a", date: "2026-02-01" }, ["2026-03-01-future"]),
    /must not be newer/,
  );
});

test("validateFollowsTargets: cycle rejected (target already follows the source)", () => {
  const entries = [
    entry({ id: "2026-01-01-a", date: "2026-01-01", type: "note" }),
    entry({ id: "2026-01-01-b", date: "2026-01-01", type: "note", follows: ["2026-01-01-a"] }),
  ];
  // a --follows b would close the loop a → b → a
  assert.throws(
    () => validateFollowsTargets(entries, { id: "2026-01-01-a", date: "2026-01-01" }, ["2026-01-01-b"]),
    /cycle/,
  );
});

test("entries outside any chain are absent from the index", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-a", date: "2026-01-01", type: "note" }),
    entry({ id: "2026-02-01-b", date: "2026-02-01", type: "note", follows: ["2026-01-01-a"] }),
    entry({ id: "2026-03-01-lonely", date: "2026-03-01", type: "pending-decision" }),
  ]);
  assert.equal(idx.has("2026-03-01-lonely"), false);
  assert.equal(idx.has("2026-01-01-a"), true);
});

// --- relations: supersedes vs extends -----------------------------------------

test("relationOf: same type supersedes; closing an open type supersedes; anything else extends", () => {
  assert.equal(relationOf("pending-decision", "decision"), "supersedes");
  assert.equal(relationOf("todo", "note"), "supersedes");
  assert.equal(relationOf("todo", "todo"), "supersedes");
  assert.equal(relationOf("decision", "decision"), "supersedes");
  assert.equal(relationOf("note", "note"), "supersedes");
  assert.equal(relationOf("decision", "meeting"), "extends");
  assert.equal(relationOf("note", "pending-decision"), "extends");
  assert.equal(relationOf("pending-decision", "meeting"), "extends");
  assert.equal(relationOf("incident", "decision"), "extends");
});

test("linear chain: the note is extended by the pending item, which is superseded by the decision", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-note", date: "2026-01-01", type: "note" }),
    entry({ id: "2026-02-01-pending", date: "2026-02-01", type: "pending-decision", follows: ["2026-01-01-note"] }),
    entry({ id: "2026-03-01-decision", date: "2026-03-01", type: "decision", follows: ["2026-02-01-pending"] }),
  ]);
  const note = idx.get("2026-01-01-note")!;
  assert.deepEqual(note.relations, { "2026-02-01-pending": "extends" });
  assert.equal(note.superseded, false);
  assert.equal(note.current.id, "2026-01-01-note");
  assert.equal(note.latest.id, "2026-03-01-decision"); // component-wide latest is unchanged

  const pending = idx.get("2026-02-01-pending")!;
  assert.deepEqual(pending.relations, { "2026-01-01-note": "extends", "2026-03-01-decision": "supersedes" });
  assert.equal(pending.superseded, true);
  assert.equal(pending.current.id, "2026-03-01-decision");

  const decision = idx.get("2026-03-01-decision")!;
  assert.equal(decision.superseded, false);
  assert.equal(decision.current.id, "2026-03-01-decision");
});

test("a meeting after a decision extends it: the decision stays current while latest moves on", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-decision", date: "2026-01-01", type: "decision" }),
    entry({ id: "2026-02-01-meeting", date: "2026-02-01", type: "meeting", follows: ["2026-01-01-decision"] }),
  ]);
  const d = idx.get("2026-01-01-decision")!;
  assert.equal(d.superseded, false);
  assert.equal(d.current.id, "2026-01-01-decision");
  assert.equal(d.latest.id, "2026-02-01-meeting");
});

test("current follows supersedes edges transitively and picks the newest", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-a", date: "2026-01-01", type: "note" }),
    entry({ id: "2026-02-01-b", date: "2026-02-01", type: "note", follows: ["2026-01-01-a"] }),
    entry({ id: "2026-03-01-c", date: "2026-03-01", type: "note", follows: ["2026-02-01-b"] }),
    entry({ id: "2026-04-01-m", date: "2026-04-01", type: "meeting", follows: ["2026-03-01-c"] }),
  ]);
  assert.equal(idx.get("2026-01-01-a")!.current.id, "2026-03-01-c");
  assert.equal(idx.get("2026-02-01-b")!.current.id, "2026-03-01-c");
  assert.equal(idx.get("2026-03-01-c")!.superseded, false);
  assert.equal(idx.get("2026-01-01-a")!.latest.id, "2026-04-01-m");
});

test("multi-parent decision supersedes every open predecessor", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-p1", date: "2026-01-01", type: "pending-decision" }),
    entry({ id: "2026-01-02-p2", date: "2026-01-02", type: "todo" }),
    entry({ id: "2026-02-01-d", date: "2026-02-01", type: "decision", follows: ["2026-01-01-p1", "2026-01-02-p2"] }),
  ]);
  assert.equal(idx.get("2026-01-01-p1")!.superseded, true);
  assert.equal(idx.get("2026-01-02-p2")!.superseded, true);
  assert.equal(idx.get("2026-01-02-p2")!.current.id, "2026-02-01-d");
});

// --- stated outcomes: closes / drops / replaces -------------------------------

const TODO = "2026-01-01-todo";

test("each explicit field gives the earlier todo its stated status, resolvedBy = the entry holding it", () => {
  for (const [field, resolution] of [["closes", "done"], ["drops", "dropped"], ["replaces", "carried-over"]] as const) {
    const idx = buildChainIndex([
      entry({ id: TODO, date: "2026-01-01", type: "todo" }),
      entry({ id: "2026-01-05-outcome", date: "2026-01-05", type: "note", follows: [TODO], [field]: [TODO] }),
    ]);
    const todo = idx.get(TODO)!;
    assert.equal(todo.status, "resolved", field);
    assert.equal(todo.resolution, resolution, field);
    assert.equal(todo.resolvedBy, "2026-01-05-outcome", field);
    assert.equal(todo.superseded, true, `${field}: the item's state moved on`);
    assert.deepEqual(entryStatus({ id: TODO, type: "todo" }, idx), { status: "resolved", resolvedBy: "2026-01-05-outcome", resolution }, field);
  }
});

test("closes and drops settle a pending decision too", () => {
  const idx = buildChainIndex([
    entry({ id: "2026-01-01-pending", date: "2026-01-01", type: "pending-decision" }),
    entry({ id: "2026-01-02-pending-b", date: "2026-01-02", type: "pending-decision" }),
    entry({ id: "2026-01-05-decision", date: "2026-01-05", type: "decision", follows: ["2026-01-01-pending"], closes: ["2026-01-01-pending"] }),
    entry({ id: "2026-01-06-note", date: "2026-01-06", type: "note", follows: ["2026-01-02-pending-b"], drops: ["2026-01-02-pending-b"] }),
  ]);
  assert.equal(idx.get("2026-01-01-pending")!.resolution, "done");
  assert.equal(idx.get("2026-01-02-pending-b")!.resolution, "dropped");
});

test("a stated outcome wins over the type rule: a meeting that closes a todo settles it", () => {
  const idx = buildChainIndex([
    entry({ id: TODO, date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-01-05-meeting", date: "2026-01-05", type: "meeting", follows: [TODO], closes: [TODO] }),
  ]);
  assert.equal(idx.get(TODO)!.status, "resolved");
  assert.equal(idx.get(TODO)!.resolution, "done");
  assert.equal(idx.get(TODO)!.relations["2026-01-05-meeting"], "supersedes");
});

test("a stated outcome beats an inferred closer, and the newest stated outcome decides", () => {
  const idx = buildChainIndex([
    entry({ id: TODO, date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-01-09-decision", date: "2026-01-09", type: "decision", follows: [TODO] }),
    entry({ id: "2026-01-03-dropped", date: "2026-01-03", type: "note", follows: [TODO], drops: [TODO] }),
    entry({ id: "2026-01-05-done", date: "2026-01-05", type: "note", follows: [TODO], closes: [TODO] }),
  ]);
  const todo = idx.get(TODO)!;
  assert.equal(todo.resolution, "done", "the newest stated outcome, not the newer inferred decision");
  assert.equal(todo.resolvedBy, "2026-01-05-done");
});

test("carried-over is the old item's status; the replacing todo is open on its own", () => {
  const idx = buildChainIndex([
    entry({ id: TODO, date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-01-08-todo-next", date: "2026-01-08", type: "todo", follows: [TODO], replaces: [TODO] }),
  ]);
  assert.equal(idx.get(TODO)!.resolution, "carried-over");
  assert.equal(idx.get(TODO)!.current.id, "2026-01-08-todo-next");
  assert.equal(idx.get("2026-01-08-todo-next")!.status, "open");
  assert.equal(idx.get("2026-01-08-todo-next")!.resolution, undefined);
});

test("an entry that states outcomes settles only what it names: its plain follows to another todo extends it", () => {
  const idx = buildChainIndex([
    entry({ id: TODO, date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-01-02-todo-b", date: "2026-01-02", type: "todo" }),
    entry({ id: "2026-01-05-note", date: "2026-01-05", type: "note", follows: [TODO, "2026-01-02-todo-b"], closes: [TODO] }),
  ]);
  assert.equal(idx.get(TODO)!.resolution, "done");
  const b = idx.get("2026-01-02-todo-b")!;
  assert.equal(b.status, "open", "a note after a todo would close it by type — not when the note states its outcomes");
  assert.equal(b.relations["2026-01-05-note"], "extends");
});

test("entries with no explicit field keep today's type rule and carry no resolution", () => {
  const idx = buildChainIndex([
    entry({ id: TODO, date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-01-05-note", date: "2026-01-05", type: "note", follows: [TODO] }),
    entry({ id: "2026-01-02-todo-b", date: "2026-01-02", type: "todo" }),
    entry({ id: "2026-01-06-meeting", date: "2026-01-06", type: "meeting", follows: ["2026-01-02-todo-b"] }),
  ]);
  assert.deepEqual(entryStatus({ id: TODO, type: "todo" }, idx), { status: "resolved", resolvedBy: "2026-01-05-note" });
  assert.equal(idx.get(TODO)!.resolution, undefined);
  assert.equal(idx.get("2026-01-02-todo-b")!.status, "open");
});

test("an explicit field counts as a link even without the matching follows (a hand edit)", () => {
  const idx = buildChainIndex([
    entry({ id: TODO, date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-01-05-note", date: "2026-01-05", type: "note", drops: [TODO] }),
  ]);
  assert.deepEqual(idx.get("2026-01-05-note")!.prev, [TODO]);
  assert.equal(idx.get(TODO)!.resolution, "dropped");
});

test("an explicit field naming a missing id is reported as dangling", () => {
  const idx = buildChainIndex([entry({ id: "2026-01-05-note", date: "2026-01-05", type: "note", closes: ["2026-01-01-gone"] })]);
  assert.deepEqual(idx.get("2026-01-05-note")!.dangling, ["2026-01-01-gone"]);
});

test("linkTargets / resolutionFor / linkRelation", () => {
  const e = { follows: ["a", "b"], closes: ["b"], drops: ["c"], replaces: ["d"] };
  assert.deepEqual(linkTargets(e), ["a", "b", "c", "d"]);
  assert.deepEqual(linkTargets({}), []);
  assert.equal(resolutionFor(e, "a"), undefined);
  assert.equal(resolutionFor(e, "b"), "done");
  assert.equal(resolutionFor(e, "c"), "dropped");
  assert.equal(resolutionFor(e, "d"), "carried-over");
  const follower = entry({ id: "2026-01-05-f", date: "2026-01-05", type: "meeting", ...e });
  assert.equal(linkRelation({ id: "b", type: "todo" }, follower), "supersedes");
  assert.equal(linkRelation({ id: "a", type: "todo" }, follower), "extends");
  assert.equal(linkRelation({ id: "a", type: "meeting" }, follower), "supersedes", "non-open targets keep the type rule");
  assert.equal(linkRelation({ id: "a", type: "todo" }, entry({ id: "x", date: "2026-01-05", type: "note", follows: ["a"] })), relationOf("todo", "note"));
});

test("validateOutcomeTargets: follows guards under each field's own flag, open types only", () => {
  const entries = [
    entry({ id: TODO, date: "2026-01-01", type: "todo" }),
    entry({ id: "2026-01-02-note", date: "2026-01-02", type: "note" }),
    entry({ id: "2026-01-02-event", date: "2026-01-02", type: "event" }),
    entry({ id: "2026-02-01-later", date: "2026-02-01", type: "todo" }),
    entry({ id: "2026-01-03-child", date: "2026-01-03", type: "todo", follows: ["2026-01-10-new"] }),
  ];
  const src = { id: "2026-01-10-new", date: "2026-01-10" };
  validateOutcomeTargets(entries, src, { closes: [TODO], drops: [], replaces: [] });
  assert.throws(() => validateOutcomeTargets(entries, src, { closes: ["2026-01-01-missing"] }), /--closes: no entry with id '2026-01-01-missing'/);
  assert.throws(() => validateOutcomeTargets(entries, src, { drops: ["2026-02-01-later"] }), /--drops: target '2026-02-01-later' .* must not be newer/);
  assert.throws(() => validateOutcomeTargets(entries, src, { replaces: [src.id] }), /--replaces: '2026-01-10-new' cannot follow itself/);
  assert.throws(() => validateOutcomeTargets(entries, src, { closes: ["2026-01-03-child"] }), /--closes: linking .* would create a cycle/);
  assert.throws(() => validateOutcomeTargets(entries, src, { closes: ["2026-01-02-note"] }), /--closes: '2026-01-02-note' is a note; only a todo or pending-decision can be settled/);
  assert.throws(() => validateOutcomeTargets(entries, src, { drops: ["2026-01-02-event"] }), /is an event/);
});

test("validateFollowsTargets sees a cycle closed through an explicit field", () => {
  const entries = [entry({ id: "2026-01-01-a", date: "2026-01-01", type: "todo", closes: ["2026-01-01-b"] })];
  assert.throws(() => validateFollowsTargets(entries, { id: "2026-01-01-b", date: "2026-01-01" }, ["2026-01-01-a"]), /would create a cycle/);
});

test("chainAncestry walks explicit fields as well as follows", async () => {
  const byId = new Map([
    ["c", { id: "c", date: "2026-01-03", replaces: ["b"] }],
    ["b", { id: "b", date: "2026-01-02", drops: ["a"] }],
    ["a", { id: "a", date: "2026-01-01" }],
  ]);
  const got = await chainAncestry(async (ids) => ids.flatMap((id) => (byId.has(id) ? [byId.get(id)!] : [])), ["c"]);
  assert.deepEqual(got.map((e) => e.id).sort(), ["a", "b", "c"]);
});

test("assertOneOutcome: one outcome per id", () => {
  assertOneOutcome({ closes: ["a", "a"], drops: ["b"], replaces: ["c"] });
  assert.throws(() => assertOneOutcome({ closes: ["a"], drops: ["a"] }), /'a' cannot be in both closes and drops/);
  assert.throws(() => assertOneOutcome({ drops: ["x"], replaces: ["x"] }), /both drops and replaces/);
});

test("same-day stated outcomes: the result does not depend on input order", () => {
  // B develops A (same day), C is unrelated; pairwise tie-breaking used to pick B or C by order.
  const a = entry({ id: "2026-01-05-c-done", date: "2026-01-05", type: "note", follows: [TODO], closes: [TODO] });
  const b = entry({ id: "2026-01-05-a-dropped", date: "2026-01-05", type: "note", follows: [TODO, a.id], drops: [TODO] });
  const c = entry({ id: "2026-01-05-b-carried", date: "2026-01-05", type: "todo", follows: [TODO], replaces: [TODO] });
  const todo = entry({ id: TODO, date: "2026-01-01", type: "todo" });
  const orders = [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]];
  const results = orders.map((o) => {
    const t = buildChainIndex([todo, ...o]).get(TODO)!;
    return `${t.resolution} ${t.resolvedBy} ${t.current.id} ${t.latest.id}`;
  });
  assert.equal(new Set(results).size, 1, results.join("\n"));
  // A is an ancestor of B, so it never wins the tie; between B and C the id decides.
  assert.equal(results[0], `carried-over ${c.id} ${c.id} ${c.id}`);
});
