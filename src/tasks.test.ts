import { test } from "node:test";
import assert from "node:assert/strict";
import { compareReady, findCycles, readiness, validateTaskLink, waitsOn, type TaskFields } from "./tasks.js";

const T = "2026-12-22";
const t = (id: string, f: Partial<TaskFields> = {}): TaskFields => ({ id, date: "2026-12-01", ...f });

test("waitsOn: blocked_by edges and parent → child edges", () => {
  const e = waitsOn([t("a", { blocked_by: ["b"] }), t("c", { parent: "p" })]);
  assert.deepEqual(e.get("a"), ["b"]);
  assert.deepEqual(e.get("p"), ["c"]);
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

test("readiness: a parent waits on open children only", () => {
  const open = new Set(["p", "c1", "c2"]);
  const items = [t("p"), t("c1", { parent: "p" }), t("c2", { parent: "p" })];
  assert.deepEqual(readiness(items, (id) => open.has(id), T).get("p")!.openChildren, ["c1", "c2"]);
  open.delete("c1"); open.delete("c2");
  assert.equal(readiness(items, (id) => open.has(id), T).get("p")!.ready, true);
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
  // c as parent of b: c waits on b, b waits on c.
  const b = { ...items[1]!, type: "todo" };
  assert.throws(() => validateTaskLink(b, "parent", ["c"], items, byId), /cycle/);
  // Fine: a blocked by b (newer target allowed; no cycle).
  validateTaskLink(a, "blocked_by", ["b"], items, byId);
  validateTaskLink(a, "parent", ["c"], items, byId);
});

test("validateTaskLink ignores an unrelated pre-existing cycle", () => {
  const items = [t("x", { blocked_by: ["y"] }), t("y", { blocked_by: ["x"] }), t("a"), t("b")];
  const byId = (id: string) => ({ id, type: "todo", open: true });
  validateTaskLink({ ...items[2]!, type: "todo" }, "blocked_by", ["b"], items, byId);
});
