import { createRequire } from "node:module";
import matter from "gray-matter";

/**
 * js-yaml as gray-matter itself loads it, so reading and writing (gray-matter's
 * own `safeDump`) are one library version, without a second dependency.
 */
const yaml = createRequire(createRequire(import.meta.url).resolve("gray-matter"))("js-yaml") as {
  safeLoad(text: string, opts: { schema: unknown }): unknown;
  safeDump(data: unknown, opts?: object): string;
  CORE_SCHEMA: unknown;
};

/**
 * gray-matter's default YAML schema types an unquoted `2026-07-01` or
 * `2026-07-01T10:30:00Z` as a JS `Date`, at any depth, and a rewrite then
 * writes it back as a timestamp (`2026-07-01T00:00:00.000Z`), or a midnight
 * timestamp as a bare date. CORE_SCHEMA is that same schema without the
 * timestamp type (and without the rarely used merge keys and explicit
 * `!!binary`, `!!set`, `!!omap`, `!!pairs` tags), so a date stays the string
 * it was written as. Nulls, booleans, numbers, lists and maps are typed as
 * before. Known date keys take the string through `isoDate`.
 */
const OPTIONS = {
  engines: {
    yaml: {
      // As gray-matter's default (a scalar or empty block is returned as is), only without timestamps.
      parse: (text: string) => yaml.safeLoad(text, { schema: yaml.CORE_SCHEMA }) as object,
      stringify: (data: object) => yaml.safeDump(data),
    },
  },
};

/** Split and parse one Markdown file's frontmatter. Every frontmatter read goes through here. */
export function readFrontmatter(raw: string): matter.GrayMatterFile<string> {
  return matter(raw, OPTIONS);
}
