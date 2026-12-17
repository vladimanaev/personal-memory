import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { DEFAULT_GRAPH } from "./schema.js";
import { INDEX_DIR } from "./ingest.js";
import { openCatalog, type CatalogEntryMeta } from "./catalog.js";
import { referencedIds } from "./graphs.js";

/**
 * Promotion review state. Capture always lands in the DEFAULT graph; entries
 * reach a shared graph only through a user-confirmed promotion review
 * (`cli.ts queue approve <id> --graph <g>`, driven by the review-queue skill)
 * or standing rules. This module provides the mechanical half of the review:
 * the per-graph candidate list and the "user said no" memory.
 *
 * Dismissals are keyed by (id, content hash): declining an entry hides it
 * from future candidate lists AS LONG AS its content is unchanged — a
 * substantive update makes it eligible for review again. Like the slug/chain
 * dismissals, this is user judgment stored in `.index/` (cheap to re-give if
 * the index dir is ever wiped).
 */
export const PROMOTION_DISMISSALS_PATH = join(INDEX_DIR, "promotion-dismissals.json");

export interface PromotionDismissal {
  id: string;
  /** Target graph the promotion was declined for (older records lack it → "public"). */
  graph?: string;
  /** Content hash at dismissal time — a changed entry is re-proposed. */
  hash: string;
  dismissedAt: string;
  reason?: string;
}

/** Dismissal target with the pre-multi-graph default applied. */
export function dismissalGraph(d: PromotionDismissal): string {
  return d.graph ?? "public";
}

export interface PromotionCandidate {
  id: string;
  date: string;
  type: string;
  title: string;
  path: string;
  /** Private ids this entry references — it cannot move until they do. */
  blockedBy: string[];
}

export async function readPromotionDismissals(): Promise<PromotionDismissal[]> {
  try {
    const parsed: unknown = JSON.parse(await readFile(PROMOTION_DISMISSALS_PATH, "utf8"));
    return Array.isArray(parsed) ? (parsed as PromotionDismissal[]) : [];
  } catch {
    return [];
  }
}

async function writePromotionDismissals(dismissals: PromotionDismissal[]): Promise<void> {
  await mkdir(INDEX_DIR, { recursive: true });
  const tmp = `${PROMOTION_DISMISSALS_PATH}.tmp`;
  await writeFile(tmp, `${JSON.stringify(dismissals, null, 2)}\n`, "utf8");
  await rename(tmp, PROMOTION_DISMISSALS_PATH);
}

/** Record "don't promote to <graph>" for an entry at its CURRENT content. */
export async function dismissPromotion(
  id: string,
  graph: string,
  reason?: string,
): Promise<PromotionDismissal> {
  const [entry] = await (await openCatalog()).byIds([id]);
  if (!entry) throw new Error(`no entry with id '${id}'`);
  if (entry.graphs.includes(graph)) throw new Error(`'${id}' is already a member of '${graph}'`);
  const dismissal: PromotionDismissal = {
    id,
    graph,
    hash: entry.hash,
    dismissedAt: new Date().toISOString(),
    ...(reason ? { reason } : {}),
  };
  const rest = (await readPromotionDismissals()).filter(
    (d) => !(d.id === id && dismissalGraph(d) === graph),
  );
  await writePromotionDismissals([...rest, dismissal]);
  return dismissal;
}

/**
 * The mechanical promotion prefilter for one target graph: private-home
 * entries not already members and not dismissed (for that graph) at their
 * current content. Semantic eligibility (the target's criteria) is the
 * agent's judgment, applied on top of this list — never here.
 */
export function promotionCandidates(
  entries: CatalogEntryMeta[],
  dismissals: PromotionDismissal[],
  opts: { graph: string; since?: string; until?: string },
): PromotionCandidate[] {
  const dismissedHash = new Map(
    dismissals.filter((d) => dismissalGraph(d) === opts.graph).map((d) => [d.id, d.hash]),
  );
  const byId = new Map(entries.map((e) => [e.id, e]));
  return entries
    .filter((e) => e.graphs.includes(DEFAULT_GRAPH) && !e.graphs.includes(opts.graph))
    .filter((e) => (opts.since ? e.date >= opts.since : true))
    .filter((e) => (opts.until ? e.date <= opts.until : true))
    .filter((e) => dismissedHash.get(e.id) !== e.hash)
    .sort((a, b) => b.date.localeCompare(a.date))
    .map((e) => ({
      id: e.id,
      date: e.date,
      type: e.type,
      title: e.title,
      path: e.path,
      blockedBy: referencedIds(e).filter((id) => {
        const t = byId.get(id);
        return t !== undefined && !t.graphs.includes(opts.graph);
      }),
    }));
}
