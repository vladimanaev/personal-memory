import { test } from "node:test";
import assert from "node:assert/strict";
import { compareReady, findCycles, readiness, validateTaskLink, waitsOn, type TaskFields } from "./tasks.js";

const T = "2026-12-22";
const t = (id: string, f: Partial<TaskFields> = {}): TaskFields => ({ id, date: "2026-12-01", ...f });

test("waitsOn: blocked_by edges and child → parent edges", () => {
  const e = waitsOn([t("a", { blocked_by: ["b"] }), t("c", { parent: "p" })]);
  assert.deepEqual(e.get("a"), ["b"]);
  assert.deepEqual(e.get("c"), ["p"]);
  assert.equal(e.get("p"), undefined);
});

test("findCycles: none, a 2-cycle, a 3-cycle via parent, and a self-loop is never built", () => {
  assert.deepEqual(findCycles(waitsOn([t("a", { blocked_by: ["b"] }), t("b")])), []);
  assert.deepEqual(findCycles(waitsOn([t("a", { blocked_by: ["b"] }), t("b", { blocked_by: ["a"] })])), [["a", "b"]]);
  // a under b, b under c, c under a
  assert.deepEqual(findCycles(waitsOn([t("a", { parent: "b" }), t("b", { parent: "c" }), t("c", { parent: "a" })])), [["a", "b", "c"]]);
  assert.deepEqual(findCycles(waitsOn([t("a", { blocked_by: ["a"] })])), []);
});

test("findCycles survives a deep chain without recursion", () => {
  const items = Array.from({ length: 20000 }, (_, i) => t(`n${i}`, { blocked_by: [`n${i + 1}`] }));
  assert.deepEqual(findCycles(waitsOn(items)), []);
});

test("readiness: open blocker blocks, closed/missing blocker does not", () => {
  const open = new Set(["a", "b"]);
  const r = readiness([t("a", { blocked_by: ["b", "gone", "closed"] }), t("b")], (id) => open.has(id), T);
  assert.deepEqual(r.get("a")!.waitingOn, ["b"]);
  assert.equal(r.get("a")!.ready, false);
  assert.equal(r.get("b")!.ready, true);
  open.delete("b");
  assert.equal(readiness([t("a", { blocked_by: ["b"] })], (id) => open.has(id), T).get("a")!.ready, true);
});

test("readiness (Beads): open children never block their parent", () => {
  const r = readiness([t("p"), t("c1", { parent: "p" }), t("c2", { parent: "p" })], () => true, T);
  assert.equal(r.get("p")!.ready, true);
  assert.equal(r.get("c1")!.ready, true);
});

test("readiness (Beads): a blocked parent blocks its children, transitively", () => {
  const open = new Set(["p", "b", "c", "g"]);
  const items = [t("p", { blocked_by: ["b"] }), t("b"), t("c", { parent: "p" }), t("g", { parent: "c" })];
  const r = readiness(items, (id) => open.has(id), T);
  assert.deepEqual(r.get("c")!.heldBy, { id: "p", reason: "blocked" });
  assert.deepEqual(r.get("g")!.heldBy, { id: "c", reason: "blocked" });
  assert.equal(r.get("g")!.ready, false);
  open.delete("b");
  const r2 = readiness(items, (id) => open.has(id), T);
  assert.equal(r2.get("c")!.ready, true);
  assert.equal(r2.get("g")!.ready, true);
});

test("readiness (Beads): a deferred parent hides its children; a closed parent holds nothing", () => {
  const items = [t("p", { defer_until: "2027-01-05" }), t("c", { parent: "p" })];
  assert.deepEqual(readiness(items, () => true, T).get("c")!.heldBy, { id: "p", reason: "deferred" });
  assert.equal(readiness(items, (id) => id !== "p", T).get("c")!.ready, true);
});

test("readiness: a hand-made parent loop holds its members as a cycle", () => {
  const r = readiness([t("a", { parent: "b" }), t("b", { parent: "a" })], () => true, T);
  assert.equal(r.get("a")!.ready, false);
  assert.equal(r.get("b")!.ready, false);
  assert.ok([r.get("a")!.heldBy?.reason, r.get("b")!.heldBy?.reason].includes("cycle"));
});

test("readiness: deferred until a later date; ready on the date itself", () => {
  const r = readiness([t("a", { defer_until: "2026-12-23" }), t("b", { defer_until: T })], () => true, T);
  assert.equal(r.get("a")!.deferred, true);
  assert.equal(r.get("a")!.ready, false);
  assert.equal(r.get("b")!.ready, true);
});

test("readiness: members of a hand-made cycle are never ready", () => {
  const r = readiness([t("a", { blocked_by: ["b"] }), t("b", { blocked_by: ["a"] })], () => true, T);
  assert.equal(r.get("a")!.ready, false);
  assert.equal(r.get("b")!.ready, false);
});

test("compareReady: overdue, then priority (unset = 2), then due, then age, then id", () => {
  const items = [
    t("p3", { priority: 3 }),
    t("unset"),
    t("p1-due", { priority: 1, due: "2027-01-10" }),
    t("p1-nodue", { priority: 1 }),
    t("p1-sooner", { priority: 1, due: "2027-01-02" }),
    t("overdue-new", { priority: 4, due: "2026-12-20" }),
    t("overdue-old", { priority: 4, due: "2026-12-01" }),
    t("p2-old", { priority: 2, date: "2026-11-01" }),
  ];
  assert.deepEqual(items.sort((a, b) => compareReady(a, b, T)).map((x) => x.id),
    ["overdue-old", "overdue-new", "p1-sooner", "p1-due", "p1-nodue", "p2-old", "unset", "p3"]);
});

test("validateTaskLink: refusals", () => {
  const items = [t("a"), t("b", { blocked_by: ["c"] }), t("c")];
  const byId = (id: string) => ({
    a: { id, type: "todo", open: true }, b: { id, type: "todo", open: true }, c: { id, type: "pending-decision", open: true },
    n: { id, type: "note", open: false }, done: { id, type: "todo", open: false },
  } as Record<string, { id: string; type: string; open: boolean }>)[id];
  const a = { ...items[0]!, type: "todo" };
  assert.throws(() => validateTaskLink(a, "blocked_by", ["a"], items, byId), /own blocker/);
  assert.throws(() => validateTaskLink(a, "blocked_by", ["x"], items, byId), /does not exist/);
  assert.throws(() => validateTaskLink(a, "blocked_by", ["n"], items, byId), /must be a todo/);
  assert.throws(() => validateTaskLink(a, "blocked_by", ["done"], items, byId), /already closed/);
  assert.throws(() => validateTaskLink({ ...a, type: "note" }, "blocked_by", ["b"], items, byId), /only todo/);
  assert.throws(() => validateTaskLink(a, "parent", ["b", "c"], items, byId), /exactly one/);
  // c → a would close a → … no: b waits on c; c blocked_by b closes b ↔ c.
  const c = { ...items[2]!, type: "pending-decision" };
  assert.throws(() => validateTaskLink(c, "blocked_by", ["b"], items, byId), /cycle: b ↔ c/);
  // c under b while b is blocked by c: c inherits from b, b waits on c.
  assert.throws(() => validateTaskLink(c, "parent", ["b"], items, byId), /cycle/);
  // Fine: a blocked by b (newer target allowed; no cycle).
  validateTaskLink(a, "blocked_by", ["b"], items, byId);
  validateTaskLink(a, "parent", ["c"], items, byId);
});

test("validateTaskLink ignores an unrelated pre-existing cycle", () => {
  const items = [t("x", { blocked_by: ["y"] }), t("y", { blocked_by: ["x"] }), t("a"), t("b")];
  const byId = (id: string) => ({ id, type: "todo", open: true });
  validateTaskLink({ ...items[2]!, type: "todo" }, "blocked_by", ["b"], items, byId);
});
