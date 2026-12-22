/**
 * The task model over open items (`todo` / `pending-decision`): priority,
 * deferral, `blocked_by` and `parent` links, and the `ready` view. Pure
 * functions over plain data — the CLI supplies the open items (hydrated, so
 * the planning fields are present) and an "is this id open" predicate built
 * from the chain index. Nothing here is persisted: readiness is computed at
 * read time, so closing a blocker makes its dependants ready again without a
 * write to them.
 */

/** The planning slice of an entry. All fields optional; absent = unset. */
export interface TaskFields {
  id: string;
  date: string;
  due?: string;
  priority?: number;
  defer_until?: string;
  blocked_by?: string[];
  parent?: string;
}

/** Every entry id `e` names through the task links: `blocked_by` and `parent`. */
export function taskLinkIds(e: { blocked_by?: string[]; parent?: string }): string[] {
  return [...new Set([...(e.blocked_by ?? []), ...(e.parent ? [e.parent] : [])])];
}

/** Priority values, 0 highest. */
export const PRIORITY_MIN = 0;
export const PRIORITY_MAX = 4;
/** Where an item without a priority ranks (Beads' default, "medium"): unset items are not buried under P3/P4. */
export const DEFAULT_PRIORITY_RANK = 2;

/**
 * The waits-on graph: `a → b` when `a`'s readiness depends on `b` —
 * `b ∈ a.blocked_by` (Beads `blocks`), or `a.parent === b` (a child inherits
 * its parent's blocked / deferred state, as in Beads; a parent does NOT wait
 * on its children).
 * Built over `items` only; an id outside `items` that `blocked_by` names is
 * still an edge target (it may be a closed or missing entry), filtered by the
 * caller's `isOpen` when readiness is judged.
 */
export function waitsOn(items: TaskFields[]): Map<string, string[]> {
  const edges = new Map<string, Set<string>>();
  const add = (from: string, to: string) => {
    if (from === to) return;
    let s = edges.get(from);
    if (!s) edges.set(from, (s = new Set()));
    s.add(to);
  };
  for (const it of items) {
    for (const b of it.blocked_by ?? []) add(it.id, b);
    if (it.parent) add(it.id, it.parent);
  }
  return new Map([...edges].map(([k, v]) => [k, [...v]]));
}

/**
 * Every cycle in `edges`, each as its member ids (one strongly connected
 * component of size > 1, or a self-loop), sorted for stable output. Iterative
 * Tarjan, so a deep hand-made chain cannot blow the stack.
 */
export function findCycles(edges: Map<string, string[]>): string[][] {
  let counter = 0;
  const index = new Map<string, number>();
  const low = new Map<string, number>();
  const onStack = new Set<string>();
  const stack: string[] = [];
  const out: string[][] = [];
  const nodes = new Set<string>([...edges.keys(), ...[...edges.values()].flat()]);
  for (const root of nodes) {
    if (index.has(root)) continue;
    const work: { v: string; i: number }[] = [{ v: root, i: 0 }];
    index.set(root, counter); low.set(root, counter); counter++;
    stack.push(root); onStack.add(root);
    while (work.length) {
      const frame = work[work.length - 1]!;
      const next = edges.get(frame.v) ?? [];
      if (frame.i < next.length) {
        const w = next[frame.i++]!;
        if (!index.has(w)) {
          index.set(w, counter); low.set(w, counter); counter++;
          stack.push(w); onStack.add(w);
          work.push({ v: w, i: 0 });
        } else if (onStack.has(w)) {
          low.set(frame.v, Math.min(low.get(frame.v)!, index.get(w)!));
        }
        continue;
      }
      work.pop();
      if (work.length) {
        const parent = work[work.length - 1]!.v;
        low.set(parent, Math.min(low.get(parent)!, low.get(frame.v)!));
      }
      if (low.get(frame.v) === index.get(frame.v)) {
        const comp: string[] = [];
        let w: string;
        do { w = stack.pop()!; onStack.delete(w); comp.push(w); } while (w !== frame.v);
        if (comp.length > 1 || (edges.get(frame.v) ?? []).includes(frame.v)) out.push(comp.sort());
      }
    }
  }
  return out.sort((a, b) => a[0]!.localeCompare(b[0]!));
}

export interface Readiness {
  id: string;
  /** True when this item's own `defer_until` is after `today`. */
  deferred: boolean;
  /** Open ids in this item's own `blocked_by`. Empty = no direct blocker. */
  waitingOn: string[];
  /**
   * Set when the item is held by its parent chain (Beads: a blocked parent
   * blocks its children, a deferred parent hides them): the nearest open
   * ancestor that is itself not ready, and why.
   */
  heldBy?: { id: string; reason: "blocked" | "deferred" | "cycle" };
  overdue: boolean;
  ready: boolean;
}

/**
 * Judge every item in `items` (the open items). `isOpen(id)` answers for any
 * id, inside `items` or not: a closed, missing or non-open-type blocker does
 * not block, and a closed or missing parent holds nothing. `today` is the
 * reader's local date (`YYYY-MM-DD`). A parent chain that loops (a hand
 * edit) holds every member with reason `cycle`.
 */
export function readiness(items: TaskFields[], isOpen: (id: string) => boolean, today: string): Map<string, Readiness> {
  const byId = new Map(items.map((it) => [it.id, it]));
  const out = new Map<string, Readiness>();
  const inProgress = new Set<string>();
  const judge = (id: string): Readiness => {
    const done = out.get(id);
    if (done) return done;
    const it = byId.get(id)!;
    const waitingOn = [...new Set(it.blocked_by ?? [])].filter((b) => b !== id && isOpen(b)).sort();
    const deferred = Boolean(it.defer_until && it.defer_until > today);
    const overdue = Boolean(it.due && it.due < today);
    let heldBy: Readiness["heldBy"];
    const p = it.parent;
    if (p && p !== id && isOpen(p) && byId.has(p)) {
      if (inProgress.has(p)) heldBy = { id: p, reason: "cycle" };
      else {
        inProgress.add(id);
        const pr = judge(p);
        inProgress.delete(id);
        if (!pr.ready) {
          heldBy = pr.heldBy?.reason === "cycle" ? { id: p, reason: "cycle" }
            : { id: p, reason: pr.waitingOn.length || pr.heldBy?.reason === "blocked" ? "blocked" : "deferred" };
        }
      }
    }
    const r: Readiness = { id, deferred, waitingOn, ...(heldBy ? { heldBy } : {}), overdue, ready: !deferred && waitingOn.length === 0 && !heldBy };
    out.set(id, r);
    return r;
  };
  for (const it of items) judge(it.id);
  return out;
}

/** The rank `priority` sorts by: unset ranks as `DEFAULT_PRIORITY_RANK`. */
export function priorityRank(p: number | undefined): number {
  return p ?? DEFAULT_PRIORITY_RANK;
}

/**
 * The `ready` order: overdue first (oldest due first), then priority (0
 * first; unset ranks as 2), then due date (soonest first, none last), then
 * age (oldest first), then id.
 */
export function compareReady(a: TaskFields, b: TaskFields, today: string): number {
  const od = (x: TaskFields) => Boolean(x.due && x.due < today);
  const [ao, bo] = [od(a), od(b)];
  if (ao !== bo) return ao ? -1 : 1;
  if (ao && bo && a.due !== b.due) return a.due!.localeCompare(b.due!);
  const pr = priorityRank(a.priority) - priorityRank(b.priority);
  if (pr) return pr;
  if (a.due !== b.due) {
    if (!a.due) return 1;
    if (!b.due) return -1;
    return a.due.localeCompare(b.due);
  }
  return a.date.localeCompare(b.date) || a.id.localeCompare(b.id);
}

export interface LinkTarget {
  id: string;
  type: string;
  open: boolean;
}

/**
 * Validate new `blocked_by` targets for `item` (or, with `field: "parent"`,
 * its one new parent): each exists, is an open todo / pending-decision, is
 * not the item itself, and the waits-on graph stays acyclic. `items` are the
 * current open items with their planning fields; `byId` resolves any id.
 * Throws with a message that names the offending id (and the cycle path).
 */
export function validateTaskLink(
  item: TaskFields & { type: string },
  field: "blocked_by" | "parent",
  targets: string[],
  items: TaskFields[],
  byId: (id: string) => LinkTarget | undefined,
): void {
  const OPEN = new Set(["todo", "pending-decision"]);
  if (!OPEN.has(item.type)) throw new Error(`${item.id} is a ${item.type} — only todo / pending-decision entries take ${field}`);
  if (field === "parent" && targets.length !== 1) throw new Error("--parent takes exactly one id");
  for (const t of targets) {
    if (t === item.id) throw new Error(`${item.id} cannot be its own ${field === "parent" ? "parent" : "blocker"}`);
    const e = byId(t);
    if (!e) throw new Error(`${field} target '${t}' does not exist`);
    if (!OPEN.has(e.type)) throw new Error(`${field} target '${t}' is a ${e.type} — it must be a todo / pending-decision`);
    if (!e.open) throw new Error(`${field} target '${t}' is already closed`);
  }
  // The graph as it would be: replace this item's own fields with the new ones.
  const others = items.filter((x) => x.id !== item.id);
  const next: TaskFields = field === "parent"
    ? { ...item, parent: targets[0] }
    : { ...item, blocked_by: [...new Set([...(item.blocked_by ?? []), ...targets])] };
  const edges = waitsOn([...others, next]);
  const cycle = findCycles(edges).find((c) => c.includes(item.id));
  if (cycle) throw new Error(`${field} would create a cycle: ${cycle.join(" ↔ ")} would wait on each other`);
  // A parent cycle (A under B under A) is a waits-on cycle too, so the check above covers it.
}
