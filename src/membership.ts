import { readFile, rm, writeFile, mkdir } from "node:fs/promises";
import { dirname } from "node:path";
import { DEFAULT_GRAPH, sortGraphs, type MemoryEntry } from "./schema.js";
import {
  entryPath,
  loadEntryFiles,
  groupEntries,
  hashBody,
  readVariants,
  serializeVariant,
  type CopyDrift,
  type StaleVariant,
} from "./ingest.js";
import { danglingTaskRefs, ensureStore, invalidateStoreCache, referencedIds, requireGraph, storeFor, validateContainment } from "./graphs.js";
import { taskLinkIds } from "./tasks.js";
import { linkTargets } from "./chains.js";
import type { Catalog } from "./catalog.js";
import { openCatalogForWrite, syncIndex } from "./store.js";
import { commitMemoryRepo } from "./memory-git.js";

/**
 * The sanctioned membership write paths (synced-copy model): copy an entry
 * into another graph, move it (replace its whole membership), remove all
 * materializations, and repair drift. Used by the CLI and the UI server —
 * never reimplemented elsewhere.
 */

/** The one entry a membership write acts on, with its body — `byIds` + `hydrate`. */
export async function requireEntry(catalog: Catalog, id: string): Promise<MemoryEntry> {
  const [meta] = await catalog.byIds([id]);
  if (!meta) throw new Error(`no entry with id '${id}'`);
  return (await catalog.hydrate([meta]))[0]!;
}

/**
 * Id lists the CLI prints verbatim. The catalog returns table order on a
 * new-format slot and corpus order on the legacy one, so every such list is
 * sorted by id before it leaves this module — both formats print the same
 * thing, and the order no longer depends on where an entry sits on disk.
 */
function sortedIds(entries: { id: string }[]): string[] {
  return entries.map((e) => e.id).sort((a, b) => a.localeCompare(b));
}

export interface SyncStats {
  added: number;
  removed: number;
  unchanged: number;
}

export interface CopyResult {
  id: string;
  to: string;
  changed: boolean;
  path?: string;
  blockedBy?: string[];
  /** `blocked_by` / `parent` ids that name no entry: a shared graph must not carry them. */
  danglingTaskRefs?: string[];
  index?: SyncStats;
  /** Set when `variantBody` was used: the home body hash it was approved against. */
  variantOf?: string;
}

/**
 * Add membership in `to` by materializing the home copy there.
 *
 * `variantBody` publishes a user-approved redaction instead of the home bytes:
 * the copy keeps the entry's id, date, type, title and every reference — only
 * the body differs — and records `variant_of_hash` so the divergence is
 * declared rather than read as drift. It is only ever supplied by the review
 * queue, after the user approved that specific text.
 */
export async function copyEntry(opts: {
  id: string;
  to: string;
  variantBody?: string;
}): Promise<CopyResult> {
  const to = requireGraph(opts.to);
  if (to === DEFAULT_GRAPH) {
    throw new Error("copy --to default is meaningless — use 'move <id> --to default' to repatriate");
  }
  const catalog = await openCatalogForWrite();
  const entry = await requireEntry(catalog, opts.id);
  if (!entry.graphs.includes(DEFAULT_GRAPH)) {
    throw new Error(
      `'${opts.id}' is not a default-graph member (graphs: ${entry.graphs.join(", ")}) — ` +
        `copies originate from the default graph; move it back first`,
    );
  }
  if (entry.graphs.includes(to)) return { id: entry.id, to, changed: false };

  // Containment: everything this entry references must already be in `to`.
  const refs = referencedIds(entry);
  const byId = new Map((await catalog.byIds(refs)).map((t) => [t.id, t]));
  const blockedBy = refs.filter((r) => {
    const t = byId.get(r);
    return t !== undefined && !t.graphs.includes(to);
  });
  const dangling = danglingTaskRefs(byId, entry);
  if (blockedBy.length > 0 || dangling.length > 0) {
    return {
      id: entry.id,
      to,
      changed: false,
      ...(blockedBy.length ? { blockedBy } : {}),
      ...(dangling.length ? { danglingTaskRefs: dangling } : {}),
    };
  }

  await ensureStore(to);
  await commitMemoryRepo(`Checkpoint before copy: ${entry.id}`, storeFor(to).dir);
  let raw: string;
  let variantOf: string | undefined;
  if (opts.variantBody === undefined) {
    raw = await readFile(entry.path, "utf8"); // home bytes, verbatim
  } else {
    variantOf = hashBody(entry.body);
    raw = serializeVariant(entry, opts.variantBody, variantOf);
  }
  const dest = entryPath(entry, to);
  await mkdir(dirname(dest), { recursive: true });
  await writeFile(dest, raw, "utf8");
  const index = await syncIndex();
  await commitMemoryRepo(`Add memory: ${entry.id}`, storeFor(to).dir);
  return { id: entry.id, to, changed: true, path: dest, index, variantOf };
}

export interface MoveResult {
  id: string;
  to: string;
  changed: boolean;
  path?: string;
  removedFrom?: string[];
  blockedBy?: { kind: "refs" | "referrers"; ids: string[] };
  /** `blocked_by` / `parent` ids that name no entry: a shared graph must not carry them. */
  danglingTaskRefs?: string[];
  index?: SyncStats;
}

/**
 * Move = replace the ENTIRE membership set with `{to}`. Every other copy is
 * removed (multi-member moves list the removals). Preconditions:
 * - outbound (to ≠ default): all referenced entries must be members of `to`;
 * - inbound: no referrer may hold a shared-graph membership the entry is
 *   leaving (that store would dangle/leak).
 */
export async function moveEntry(opts: { id: string; to: string }): Promise<MoveResult> {
  const to = requireGraph(opts.to);
  const catalog = await openCatalogForWrite();
  const entry = await requireEntry(catalog, opts.id);
  if (entry.graphs.length === 1 && entry.graphs[0] === to) {
    return { id: entry.id, to, changed: false };
  }

  const declaredVariants = Object.keys(await readVariants(entry.paths));
  if (declaredVariants.length > 0 && to !== DEFAULT_GRAPH) {
    // A variant exists to diverge from a private home. A move deletes that
    // home, so the redaction would become the entry's only copy — and if the
    // move targets the variant's own graph, the write below is skipped
    // entirely and the raw home is simply deleted out from under it.
    throw new Error(
      `'${entry.id}' has a published variant copy in ${declaredVariants.join(", ")} — ` +
        `a variant needs its private home to diverge from. ` +
        `Repatriate first: move ${entry.id} --to default (which drops the variants)`,
    );
  }

  if (to !== DEFAULT_GRAPH) {
    const refs = referencedIds(entry);
    const byId = new Map((await catalog.byIds(refs)).map((t) => [t.id, t]));
    const violators = refs.filter((r) => {
      const t = byId.get(r);
      return t !== undefined && !t.graphs.includes(to);
    });
    const dangling = danglingTaskRefs(byId, entry);
    if (violators.length > 0 || dangling.length > 0) {
      return {
        id: entry.id,
        to,
        changed: false,
        ...(violators.length ? { blockedBy: { kind: "refs" as const, ids: violators } } : {}),
        ...(dangling.length ? { danglingTaskRefs: dangling } : {}),
      };
    }
  }
  const leaving = entry.graphs.filter((g) => g !== to);
  // A referrer blocks when it sits in a shared graph the entry is leaving.
  const blockingReferrers = (await catalog.referrers(entry.id)).filter(
    (e) => e.id !== entry.id && e.graphs.some((g) => g !== DEFAULT_GRAPH && leaving.includes(g)),
  );
  if (blockingReferrers.length > 0) {
    return {
      id: entry.id,
      to,
      changed: false,
      blockedBy: { kind: "referrers", ids: sortedIds(blockingReferrers) },
    };
  }

  const affected = sortGraphs([...entry.graphs, to]);
  await ensureStore(to);
  for (const g of affected) {
    await commitMemoryRepo(`Checkpoint before move: ${entry.id}`, storeFor(g).dir);
  }

  const raw = await readFile(entry.path, "utf8");
  const dest = entryPath(entry, to);
  if (!entry.graphs.includes(to)) {
    await mkdir(dirname(dest), { recursive: true });
    await writeFile(dest, raw, "utf8");
  }
  const removedFrom: string[] = [];
  for (const g of entry.graphs) {
    if (g === to) continue;
    await rm(entry.paths[g]!);
    removedFrom.push(g);
  }

  const index = await syncIndex();
  // Shared repos get context-free messages; only the default repo records
  // where the entry went.
  for (const g of affected) {
    const msg =
      g === DEFAULT_GRAPH
        ? `Move memory: ${entry.id} → ${to}`
        : g === to
          ? `Add memory: ${entry.id}`
          : `Remove memory: ${entry.id}`;
    await commitMemoryRepo(msg, storeFor(g).dir);
  }
  return { id: entry.id, to, changed: true, path: dest, removedFrom, index };
}

export interface RemoveResult {
  id: string;
  paths: string[];
  graphs: string[];
  blockedBy?: string[];
  followers?: string[];
  /** Entries whose `blocked_by` / `parent` name the removed id (the link will dangle). */
  taskDependents?: string[];
  index?: SyncStats;
}

/** Delete every materialization of an entry (content stays in each repo's history). */
export async function removeEntry(id: string): Promise<RemoveResult> {
  const catalog = await openCatalogForWrite();
  const target = await requireEntry(catalog, id);

  const refs = await catalog.referrers(id);
  const referrers = refs.filter((e) => e.sources?.includes(id));
  if (referrers.length) {
    return { id, paths: [], graphs: target.graphs, blockedBy: sortedIds(referrers) };
  }
  const followers = sortedIds(refs.filter((e) => linkTargets(e).includes(id)));
  const taskDependents = sortedIds(refs.filter((e) => taskLinkIds(e).includes(id)));

  for (const g of target.graphs) {
    await commitMemoryRepo(`Checkpoint before remove: ${id}`, storeFor(g).dir);
  }
  const paths = target.graphs.map((g) => target.paths[g]!);
  for (const p of paths) await rm(p);
  const index = await syncIndex();
  for (const g of target.graphs) {
    await commitMemoryRepo(`Remove memory: ${id}`, storeFor(g).dir);
  }
  return { id, paths, graphs: target.graphs, followers, taskDependents, index };
}

export interface DeleteGraphResult {
  slug: string;
  deleted: boolean;
  /** Entries whose ONLY membership is this graph — deletion would destroy them. */
  soleMembers?: string[];
  /** Synced copies removed (the entries live on in their other graphs). */
  copiesRemoved: number;
  /** Distribution rules that targeted this graph and were removed with it. */
  rulesRemoved: number;
  /** Pending review-queue rows for this graph, dropped with it. */
  queueRowsRemoved: number;
  index?: SyncStats;
}

/**
 * Delete a whole shared graph: its directory (nested repo included) is
 * removed permanently. Refused for the default graph, and BLOCKED while any
 * entry's only membership is this graph (move those out first) — synced
 * copies are safe to drop because their home lives in the default graph.
 * Rules targeting the graph are removed alongside it (they would otherwise
 * make the rules config invalid). The caller is responsible for user
 * confirmation — this is irreversible (the store's git history goes with it).
 */
export async function deleteGraph(slug: string): Promise<DeleteGraphResult> {
  const graph = requireGraph(slug);
  if (graph === DEFAULT_GRAPH) throw new Error("the default graph cannot be deleted");
  const members = await (await openCatalogForWrite()).filter({ graph });
  const soleMembers = sortedIds(members.filter((e) => e.graphs.length === 1));
  if (soleMembers.length > 0) {
    return {
      slug: graph,
      deleted: false,
      soleMembers,
      copiesRemoved: 0,
      rulesRemoved: 0,
      queueRowsRemoved: 0,
    };
  }

  // Drop rules that target this graph BEFORE the registry loses it, so the
  // rules config never points at a nonexistent graph.
  let rulesRemoved = 0;
  const { readRules, writeRules } = await import("./graph-rules.js");
  try {
    const rules = await readRules();
    const keep = rules.filter((r) => r.graph !== graph);
    rulesRemoved = rules.length - keep.length;
    if (rulesRemoved > 0) await writeRules(keep);
  } catch {
    // unreadable rules config — leave it for the user; deletion proceeds
  }

  // Pending proposals for a graph that no longer exists are noise; the queue
  // would reconcile them away on the next read, but dropping them here keeps
  // the file honest and the deletion self-contained.
  let queueRowsRemoved = 0;
  const { purgeGraph } = await import("./graph-queue.js");
  try {
    queueRowsRemoved = await purgeGraph(graph);
  } catch {
    // unreadable queue — leave it; reconciliation drops the rows anyway
  }

  const store = storeFor(graph);
  await rm(store.dir, { recursive: true, force: true });
  invalidateStoreCache();
  const index = await syncIndex(); // former copies lose a membership; rows rewrite
  return {
    slug: graph,
    deleted: true,
    copiesRemoved: members.length,
    rulesRemoved,
    queueRowsRemoved,
    index,
  };
}

export interface SyncGraphsReport {
  drift: CopyDrift[];
  repaired: string[];
  /** Multi-member entries missing their private home (report-only). */
  homeViolations: { id: string; graphs: string[] }[];
  /** Containment violations across the corpus (report-only). */
  containmentViolations: { id: string; graph: string; targets: string[] }[];
  /**
   * Published variants whose home body has moved on (report-only, never
   * repaired — see the note on the repair loop). These are what the review
   * queue re-proposes so the user can re-approve or re-draft.
   */
  staleVariants: StaleVariant[];
  /** Copies claiming `variant_of_hash` that cannot be variants (report-only). */
  variantViolations: { id: string; graph: string; reason: string }[];
}

/**
 * Corpus-wide consistency check + drift repair. Drifted copies are repaired
 * by rewriting every non-private copy from the private bytes (private wins),
 * checkpointed per store. Home/containment violations are reported, never
 * auto-fixed (they need a human decision: copy targets or move entries), and
 * so are stale variants — a declared variant is a user-approved redaction, so
 * "repairing" it would publish the private wording it was written to keep out.
 */
export async function syncGraphs(opts: { dryRun?: boolean } = {}): Promise<SyncGraphsReport> {
  const files = await loadEntryFiles();
  const { entries, drift, staleVariants, variantViolations } = groupEntries(files, "collect");

  const homeViolations = entries
    .filter((e) => e.graphs.length > 1 && !e.graphs.includes(DEFAULT_GRAPH))
    .map((e) => ({ id: e.id, graphs: e.graphs }));

  const byId = new Map(entries.map((e) => [e.id, e]));
  const containmentViolations: SyncGraphsReport["containmentViolations"] = [];
  for (const e of entries) {
    for (const g of e.graphs) {
      if (g === DEFAULT_GRAPH) continue;
      const refs = referencedIds(e);
      const bad = refs.filter((r) => {
        const t = byId.get(r);
        return t !== undefined && !t.graphs.includes(g);
      });
      if (bad.length) containmentViolations.push({ id: e.id, graph: g, targets: bad });
    }
  }

  const repaired: string[] = [];
  if (!opts.dryRun) {
    for (const d of drift) {
      const home = d.copies.find((c) => c.graph === DEFAULT_GRAPH);
      if (!home) continue; // no private copy to win — report-only (shows as drift)
      const raw = await readFile(home.path, "utf8");
      const others = d.copies.filter((c) => c.graph !== DEFAULT_GRAPH);
      for (const c of others) {
        await commitMemoryRepo(`Checkpoint before graph sync: ${d.id}`, storeFor(c.graph).dir);
      }
      // `d.copies` comes from groupEntries' plain set, so a declared variant
      // is never in `others` and can never be overwritten here.
      for (const c of others) await writeFile(c.path, raw, "utf8");
      for (const c of others) {
        await commitMemoryRepo(`Sync memory: ${d.id}`, storeFor(c.graph).dir);
      }
      repaired.push(d.id);
    }
    if (repaired.length) await syncIndex();
  }
  return {
    drift,
    repaired,
    homeViolations,
    containmentViolations,
    staleVariants,
    variantViolations: variantViolations.map((v) => ({ id: v.id, graph: v.graph, reason: v.reason })),
  };
}
