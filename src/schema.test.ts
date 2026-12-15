import { test } from "node:test";
import assert from "node:assert/strict";
import { FrontmatterFields, FrontmatterSchema } from "./schema.js";

const base = { id: "2026-01-05-note", date: "2026-01-05", type: "note", title: "Note" };

test("frontmatter: closes / drops / replaces are optional slug lists", () => {
  const fm = FrontmatterSchema.parse({ ...base, follows: ["2026-01-01-a", "2026-01-01-b"], closes: ["2026-01-01-a"], drops: ["2026-01-01-b"] });
  assert.deepEqual(fm.closes, ["2026-01-01-a"]);
  assert.deepEqual(fm.drops, ["2026-01-01-b"]);
  assert.equal(fm.replaces, undefined);
  assert.equal(FrontmatterSchema.safeParse({ ...base, closes: ["Not A Slug"] }).success, false);
});

test("frontmatter: one outcome per id — the same id in two fields is refused at parse time", () => {
  const r = FrontmatterSchema.safeParse({ ...base, closes: ["2026-01-01-a"], drops: ["2026-01-01-a"] });
  assert.equal(r.success, false);
  assert.match(r.error!.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("\n"), /drops: '2026-01-01-a' is also in closes/);
  assert.equal(FrontmatterSchema.safeParse({ ...base, drops: ["2026-01-01-a"], replaces: ["2026-01-01-a"] }).success, false);
  assert.equal(FrontmatterSchema.safeParse({ ...base, closes: ["2026-01-01-a", "2026-01-01-a"] }).success, true, "a repeat within one field is not a conflict");
});

test("FrontmatterFields validates a single field", () => {
  assert.doesNotThrow(() => FrontmatterFields.tags.parse(["ok-tag"]));
  assert.throws(() => FrontmatterFields.title.parse(""));
});
