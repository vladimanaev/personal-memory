import type { MemoryEntry, MemoryType } from "./schema.js";

/**
 * Derived view over the `follows` links: a chain is a connected component of
 * entries describing one evolving matter (note → pending-decision → decision).
 * Everything here is computed at read time from the Markdown source of truth —
 * nothing is persisted, so it can never drift.
 */
export type ChainRelation = "supersedes" | "extends";

/** The slice of an entry the chain index needs — catalogs supply this without bodies. */
export type ChainSource = Pick<MemoryEntry, "id" | "type" | "date" | "updated" | "follows" | "closes" | "drops" | "replaces">;

/** The outcome an explicit link field records for an earlier open item. */
export type Resolution = "done" | "dropped" | "carried-over";

/** Each explicit link field and the outcome it records. */
export const LINK_FIELDS = { closes: "done", drops: "dropped", replaces: "carried-over" } as const satisfies Record<string, Resolution>;
export type LinkField = keyof typeof LINK_FIELDS;

type Links = Pick<MemoryEntry, "follows" | "closes" | "drops" | "replaces">;

/**
 * Every earlier entry `e` links to: `follows` plus the explicit fields. The
 * CLI writes an explicit id into `follows` too; a hand edit may not, and the
 * link must still count.
 */
export function linkTargets(e: Links): string[] {
  return [...new Set([...(e.follows ?? []), ...(e.closes ?? []), ...(e.drops ?? []), ...(e.replaces ?? [])])];
}

/** The outcome `follower` records for `target` through an explicit field, if any. */
export function resolutionFor(follower: Links, target: string): Resolution | undefined {
  for (const field of Object.keys(LINK_FIELDS) as LinkField[]) {
    if (follower[field]?.includes(target)) return LINK_FIELDS[field];
  }
  return undefined;
}

function hasOutcomes(e: Links): boolean {
  return Boolean(e.closes?.length || e.drops?.length || e.replaces?.length);
}

export interface ChainAnnotation {
  /** Valid link targets of this entry — `follows` plus explicit fields (dangling ids filtered out). */
  prev: string[];
  /** Entries that declare this one in their `follows` (derived reverse links). */
  next: string[];
  /**
   * Per neighbour (prev or next): whether the LATER of the two replaces the
   * earlier one's state (`supersedes`) or only adds to it (`extends`).
   * Derived from types and explicit outcomes — see `linkRelation`.
   */
  relations: Record<string, ChainRelation>;
  /** True when some follower supersedes this entry: its state is stale. */
  superseded: boolean;
  /**
   * The entry that now holds this matter's state: the newest reachable over
   * `supersedes` edges only; the entry itself when nothing supersedes it.
   */
  current: { id: string; type: MemoryType; date: string };
  /** The most current member of the whole chain, by max(date, updated). */
  latest: { id: string; type: MemoryType; date: string };
  /**
   * For open types only: the entry that settles this matter — among the
   * direct followers that supersede it, the `decision`, else the newest.
   */
  resolvedBy?: string;
  /**
   * Only on `pending-decision` / `todo`: resolved iff a direct follower
   * supersedes it (see `linkRelation`); extending followers leave it open.
   */
  status?: "open" | "resolved";
  /**
   * Only when `status` is `resolved` through an explicit field (`closes`,
   * `drops`, `replaces`) on `resolvedBy`. Absent for an item settled by the
   * type rule alone — that closure is inferred, not stated.
   */
  resolution?: Resolution;
  /** `follows` ids that no longer exist (e.g. after `remove`). */
  dangling?: string[];
}

/** Types that stay `[open]` until a follower settles them. */
export const OPEN_TYPES: ReadonlySet<MemoryType> = new Set(["pending-decision", "todo"]);

/** Types whose follower settles an open item (`pending-decision` / `todo`). */
const CLOSING_TYPES: ReadonlySet<MemoryType> = new Set([
  "decision",
  "todo",
  "note",
  "event",
  "achievement",
]);

/**
 * A follower SUPERSEDES its predecessor when it is the same type (a newer
 * decision replaces a decision, a newer note a note) or when it closes an
 * open type (a decision/todo/note/event/achievement after a pending-decision
 * or todo). Anything else — a meeting after a decision, a pending item raised
 * from a note — EXTENDS: the earlier entry is still the state, developments
 * were added.
 */
export function relationOf(predecessor: MemoryType, follower: MemoryType): ChainRelation {
  if (follower === predecessor) return "supersedes";
  if (OPEN_TYPES.has(predecessor) && CLOSING_TYPES.has(follower)) return "supersedes";
  return "extends";
}

/**
 * `relationOf` for one concrete link. An explicit outcome always supersedes,
 * whatever the two types. A follower that records explicit outcomes has said
 * which open items it settles, so its plain `follows` to any other open item
 * only extends that item.
 */
export function linkRelation(target: Pick<ChainSource, "id" | "type">, follower: ChainSource): ChainRelation {
  if (resolutionFor(follower, target.id)) return "supersedes";
  if (hasOutcomes(follower) && OPEN_TYPES.has(target.type)) return "extends";
  return relationOf(target.type, follower.type);
}

/** The date an entry last "spoke": `updated` when newer than `date`. */
function refDate(e: Pick<MemoryEntry, "date" | "updated">): string {
  return e.updated && e.updated > e.date ? e.updated : e.date;
}

function push(map: Map<string, string[]>, key: string, value: string): void {
  const xs = map.get(key);
  if (xs) xs.push(value);
  else map.set(key, [value]);
}

/** Ids of all transitive descendants, in BFS order; cycle-safe. */
function descendants(id: string, next: Map<string, string[]>): string[] {
  const seen = new Set<string>([id]);
  const out: string[] = [];
  const queue = [...(next.get(id) ?? [])];
  while (queue.length) {
    const cur = queue.shift()!;
    if (seen.has(cur)) continue;
    seen.add(cur);
    out.push(cur);
    queue.push(...(next.get(cur) ?? []));
  }
  return out;
}

/**
 * Display status for an entry: chained open-types report their chain status;
 * an UNLINKED pending-decision/todo is simply open. Non-open types have none.
 */
export function entryStatus(
  e: Pick<MemoryEntry, "id" | "type">,
  index: Map<string, ChainAnnotation>,
): { status: "open" | "resolved"; resolvedBy?: string; resolution?: Resolution } | undefined {
  if (!OPEN_TYPES.has(e.type)) return undefined;
  const annotation = index.get(e.id);
  if (!annotation?.status) return { status: "open" };
  return annotation.status === "resolved"
    ? {
        status: "resolved",
        ...(annotation.resolvedBy ? { resolvedBy: annotation.resolvedBy } : {}),
        ...(annotation.resolution ? { resolution: annotation.resolution } : {}),
      }
    : { status: "open" };
}

/** The slice of an entry the `follows` guards read — a catalog meta satisfies it. */
export type FollowsSource = Pick<MemoryEntry, "id" | "date" | "follows" | "closes" | "drops" | "replaces">;

/**
 * Write-time guard for new `follows` links: every target must exist, be no
 * newer than the follower, not be the follower itself, and not already follow
 * the follower (directly or transitively) — so the CLI can never create a
 * cycle. `source` may be an entry that does not exist yet (a fresh capture).
 * `entries` must cover each target's ancestry (see `chainAncestry`). `flag`
 * names the option in errors (`--closes` etc. reuse these rules).
 */
export function validateFollowsTargets(
  entries: FollowsSource[],
  source: { id: string; date: string },
  targets: string[],
  flag = "--follows",
): void {
  const byId = new Map(entries.map((e) => [e.id, e] as const));
  for (const target of targets) {
    if (target === source.id) {
      throw new Error(`${flag}: '${source.id}' cannot follow itself`);
    }
    const t = byId.get(target);
    if (!t) throw new Error(`${flag}: no entry with id '${target}'`);
    if (t.date > source.date) {
      throw new Error(
        `${flag}: target '${target}' (${t.date}) must not be newer than '${source.id}' (${source.date})`,
      );
    }
    // Walk the target's ancestry (its own links, transitively): reaching the
    // source means the new link would close a loop.
    const seen = new Set<string>();
    const queue = linkTargets(t);
    while (queue.length) {
      const cur = queue.shift()!;
      if (cur === source.id) {
        throw new Error(`${flag}: linking '${source.id}' → '${target}' would create a cycle`);
      }
      if (seen.has(cur)) continue;
      seen.add(cur);
      const e = byId.get(cur);
      if (e) queue.push(...linkTargets(e));
    }
  }
}

/**
 * Write-time guard for the explicit link fields: each field's targets pass
 * `validateFollowsTargets` under the field's own flag, and each must be a
 * `todo` or `pending-decision` — no other type has a status to settle.
 */
export function validateOutcomeTargets(
  entries: (FollowsSource & Pick<MemoryEntry, "type">)[],
  source: { id: string; date: string },
  outcomes: Partial<Record<LinkField, string[]>>,
): void {
  const byId = new Map(entries.map((e) => [e.id, e] as const));
  for (const field of Object.keys(LINK_FIELDS) as LinkField[]) {
    const targets = outcomes[field] ?? [];
    validateFollowsTargets(entries, source, targets, `--${field}`);
    for (const target of targets) {
      const t = byId.get(target)!;
      if (!OPEN_TYPES.has(t.type)) {
        throw new Error(`--${field}: '${target}' is ${/^[aeiou]/.test(t.type) ? "an" : "a"} ${t.type}; only a todo or pending-decision can be settled`);
      }
    }
  }
}

/** An earlier item gets one outcome per entry: an id named by two explicit fields is refused. */
export function assertOneOutcome(outcomes: Partial<Record<LinkField, string[]>>): void {
  const seen = new Map<string, LinkField>();
  for (const field of Object.keys(LINK_FIELDS) as LinkField[]) {
    for (const id of outcomes[field] ?? []) {
      const other = seen.get(id);
      if (other && other !== field) throw new Error(`'${id}' cannot be in both ${other} and ${field}`);
      seen.set(id, field);
    }
  }
}

/**
 * Transitive `follows` ancestry of `ids` (the ids themselves included),
 * fetched in BFS batches through `lookup` — the catalog-backed input
 * `validateFollowsTargets` needs when the whole corpus is not in memory.
 * Cycle-safe: an id is looked up at most once.
 */
export async function chainAncestry<T extends FollowsSource>(
  lookup: (ids: string[]) => Promise<T[]>,
  ids: string[],
): Promise<T[]> {
  const seen = new Map<string, T>();
  let frontier = [...new Set(ids)];
  while (frontier.length) {
    const batch = await lookup(frontier.filter((id) => !seen.has(id)));
    for (const e of batch) seen.set(e.id, e);
    frontier = [...new Set(batch.flatMap(linkTargets))].filter((id) => !seen.has(id));
  }
  return [...seen.values()];
}

/**
 * Build the chain index: only entries participating in a chain (linking,
 * linked-to, or carrying dangling links) get an annotation; everything else is
 * absent. O(component) per entry — trivial at this corpus size.
 */
export function buildChainIndex(entries: ChainSource[]): Map<string, ChainAnnotation> {
  const byId: Map<string, ChainSource> = new Map(entries.map((e) => [e.id, e] as const));
  const prev = new Map<string, string[]>();
  const next = new Map<string, string[]>();
  const dangling = new Map<string, string[]>();

  for (const e of entries) {
    for (const target of linkTargets(e)) {
      if (target === e.id) continue; // defensive: self-links are meaningless
      if (byId.has(target)) {
        push(prev, e.id, target);
        push(next, target, e.id);
      } else {
        push(dangling, e.id, target);
      }
    }
  }

  const members = new Set<string>([...prev.keys(), ...next.keys(), ...dangling.keys()]);
  const index = new Map<string, ChainAnnotation>();
  if (members.size === 0) return index;

  /**
   * The newest of `ids` by refDate. Among same-day candidates topology
   * decides — a link points at the newer development, so a candidate that
   * another tied candidate descends from is never the newest — and only then
   * the id. Choosing over the whole set (not pairwise) keeps the answer
   * independent of input order.
   */
  const newestOf = (ids: string[]): string => {
    const top = ids.reduce((m, id) => (refDate(byId.get(id)!) > m ? refDate(byId.get(id)!) : m), "");
    const tied = ids.filter((id) => refDate(byId.get(id)!) === top);
    const leaves = tied.filter((a) => !tied.some((b) => b !== a && descendants(a, next).includes(b)));
    return (leaves.length ? leaves : tied).reduce((a, b) => (b.localeCompare(a) > 0 ? b : a));
  };

  // Latest member per connected component (undirected walk over valid links).
  const latestOf = new Map<string, string>();
  const assigned = new Set<string>();
  for (const start of members) {
    if (assigned.has(start)) continue;
    const component: string[] = [];
    const queue = [start];
    while (queue.length) {
      const cur = queue.pop()!;
      if (assigned.has(cur)) continue;
      assigned.add(cur);
      component.push(cur);
      queue.push(...(prev.get(cur) ?? []), ...(next.get(cur) ?? []));
    }
    const latest = newestOf(component);
    for (const id of component) latestOf.set(id, latest);
  }

  // Reverse links restricted to superseding followers: `current` walks these.
  const supersedingNext = new Map<string, string[]>();
  for (const [target, followers] of next) {
    const t = byId.get(target)!;
    for (const f of followers) {
      if (linkRelation(t, byId.get(f)!) === "supersedes") push(supersedingNext, target, f);
    }
  }

  for (const id of members) {
    const e = byId.get(id)!;
    const latestEntry = byId.get(latestOf.get(id)!)!;
    const relations: Record<string, ChainRelation> = {};
    for (const p of prev.get(id) ?? []) relations[p] = linkRelation(byId.get(p)!, e);
    for (const n of next.get(id) ?? []) relations[n] = linkRelation(e, byId.get(n)!);
    const replacements = descendants(id, supersedingNext);
    const currentEntry = byId.get(replacements.length ? newestOf(replacements) : id)!;
    const annotation: ChainAnnotation = {
      prev: prev.get(id) ?? [],
      next: next.get(id) ?? [],
      relations,
      superseded: replacements.length > 0,
      current: { id: currentEntry.id, type: currentEntry.type, date: currentEntry.date },
      latest: { id: latestEntry.id, type: latestEntry.type, date: latestEntry.date },
    };
    const danglingIds = dangling.get(id);
    if (danglingIds) annotation.dangling = danglingIds;

    if (OPEN_TYPES.has(e.type)) {
      // An explicit outcome wins: the newest direct follower that records one
      // decides it. Otherwise only a direct superseding follower settles an
      // open item; a meeting, summary or pending item after it (and anything
      // reached through one) merely extends it.
      const stated = (next.get(id) ?? []).filter((f) => resolutionFor(byId.get(f)!, id));
      const closers = supersedingNext.get(id) ?? [];
      if (stated.length > 0) {
        const by = newestOf(stated);
        annotation.status = "resolved";
        annotation.resolvedBy = by;
        annotation.resolution = resolutionFor(byId.get(by)!, id);
      } else if (closers.length === 0) {
        annotation.status = "open";
      } else {
        annotation.status = "resolved";
        annotation.resolvedBy =
          closers.find((d) => byId.get(d)!.type === "decision") ?? newestOf(closers);
      }
    }

    index.set(id, annotation);
  }

  return index;
}
