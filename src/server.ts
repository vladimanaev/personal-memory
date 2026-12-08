import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { readFile } from "node:fs/promises";
import { join, relative } from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath } from "node:url";
import { spawn } from "node:child_process";
import { ROOT } from "./ingest.js";
import { search, indexStatus, type SearchFilters } from "./store.js";
import { MissingIndexError, openCatalog, type Catalog } from "./catalog.js";
import { loadConnectors, loadConnectorState, writeConnector, relConnector } from "./connectors.js";
import { loadSources, saveSource, setSourceEnabled, relSource } from "./sources.js";
import {
  DEFAULT_GRAPH,
  createGraph,
  invalidateStoreCache,
  listGraphStores,
  loadGraphManifest,
  storeFor,
  writeGraphManifest,
} from "./graphs.js";
import { enqueueRules, readRules, writeRules, type GraphRule } from "./graph-rules.js";
import { getMaintenanceSnapshot, launchMaintenanceRun, startMaintenanceScheduler } from "./scheduled-maintenance.js";
import { applyChainLink, dismissSlugSuggestion, mergeSlugs, type SlugKind } from "./graph-maintenance.js";
import { buildChainIndex } from "./chains.js";
import { unknownFrontmatter } from "./schema.js";

const UI_DIR = fileURLToPath(new URL("./ui/", import.meta.url));

// Explicit whitelist — no generic static handler, no traversal surface.
const STATIC: Record<string, { file: string; mime: string }> = {
  "/": { file: "index.html", mime: "text/html; charset=utf-8" },
  "/index.html": { file: "index.html", mime: "text/html; charset=utf-8" },
  "/app.js": { file: "app.js", mime: "text/javascript; charset=utf-8" },
  "/graph.js": { file: "graph.js", mime: "text/javascript; charset=utf-8" },
  "/graph-model.js": { file: "graph-model.js", mime: "text/javascript; charset=utf-8" },
  "/graph-sim.js": { file: "graph-sim.js", mime: "text/javascript; charset=utf-8" },
  "/graphs-map.js": { file: "graphs-map.js", mime: "text/javascript; charset=utf-8" },
  "/queue-map.js": { file: "queue-map.js", mime: "text/javascript; charset=utf-8" },
  "/combobox.js": { file: "combobox.js", mime: "text/javascript; charset=utf-8" },
  "/style.css": { file: "style.css", mime: "text/css; charset=utf-8" },
};

type LogValue = string | number | boolean | undefined;

const DEFAULT_SLOW_MS = 1000;

function slowRequestMs(): number {
  const raw = process.env.MEMORY_UI_SLOW_MS;
  if (!raw?.trim()) return DEFAULT_SLOW_MS;
  const value = Number(raw);
  return Number.isFinite(value) && value >= 0 ? value : DEFAULT_SLOW_MS;
}

function formatLogValue(value: Exclude<LogValue, undefined>): string {
  if (typeof value === "number" || typeof value === "boolean") return String(value);
  return /^[A-Za-z0-9._~:/-]+$/.test(value) ? value : JSON.stringify(value);
}

function log(level: "info" | "warn" | "error", message: string, fields: Record<string, LogValue> = {}): void {
  const suffix = Object.entries(fields)
    .filter((entry): entry is [string, Exclude<LogValue, undefined>] => entry[1] !== undefined)
    .map(([key, value]) => `${key}=${formatLogValue(value)}`)
    .join(" ");
  const line = `${new Date().toISOString()} ${level} ${message}${suffix ? ` ${suffix}` : ""}`;
  if (level === "error") console.error(line);
  else if (level === "warn") console.warn(line);
  else console.log(line);
}

function logError(message: string, err: unknown, fields: Record<string, LogValue> = {}): void {
  const error = err instanceof Error ? err.message : String(err);
  log("error", message, { ...fields, error });
  if (err instanceof Error && err.stack) console.error(err.stack);
}

function sendJson(res: ServerResponse, status: number, body: unknown): void {
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
  });
  res.end(JSON.stringify(body));
}

/**
 * Open the active slot's catalog for a read endpoint. A read never builds a
 * slot (see catalog.ts), so an unbuilt format-2 slot throws `MissingIndexError`
 * — the one failure mode `openCatalog` documents — which is reported as a 503
 * with the CLI's own fix-it message rather than surfacing as a 500. Any OTHER
 * throw (I/O error, programming bug) is rethrown so the request handler's own
 * catch logs it and answers 500 — it must never be mistaken for the benign
 * "no index yet" case. `open` is injectable for unit tests only; production
 * callers always use the default. Returns `undefined` (having already
 * responded) when the catalog could not be opened.
 */
export async function openCatalogOr503(
  res: ServerResponse,
  open: () => Promise<Catalog> = openCatalog,
): Promise<Catalog | undefined> {
  try {
    return await open();
  } catch (err) {
    if (err instanceof MissingIndexError) {
      sendJson(res, 503, { error: err.message });
      return undefined;
    }
    throw err;
  }
}

async function apiData(res: ServerResponse): Promise<void> {
  const catalog = await openCatalogOr503(res);
  if (!catalog) return;
  const [index, metas] = await Promise.all([indexStatus(), catalog.all()]);
  // Deterministic across both slot formats: newest first, id tiebreak — the
  // legacy slot's file-scan order and a Lance slot's table order otherwise
  // disagree on same-date entries.
  const sorted = [...metas].sort((a, b) => b.date.localeCompare(a.date) || a.id.localeCompare(b.id));
  const chainIndex = buildChainIndex(await catalog.linked());
  const entries = await catalog.hydrate(sorted);
  const payload = entries.map((e) => {
    const chain = chainIndex.get(e.id);
    const paths = Object.fromEntries(
      Object.entries(e.paths).map(([g, p]) => [g, relative(ROOT, p)]),
    );
    // Keys this version does not know stay on disk, not in the UI's payload,
    // where one could pass for a field the UI derives (`chain`, `ghost`).
    const extra = unknownFrontmatter(e);
    const known = Object.fromEntries(Object.entries(e).filter(([k]) => !(k in extra)));
    return { ...known, path: relative(ROOT, e.path), paths, ...(chain ? { chain } : {}) };
  });
  sendJson(res, 200, { generatedAt: new Date().toISOString(), index, entries: payload });
}

async function apiSearch(res: ServerResponse, params: URLSearchParams): Promise<void> {
  // Repeatable: /api/search?q=phrasing+one&q=phrasing+two — all fused.
  const queries = params.getAll("q").map((q) => q.trim()).filter(Boolean);
  if (queries.length === 0) {
    sendJson(res, 400, { error: "missing q" });
    return;
  }
  const graphParam = params.get("graph");
  if (graphParam) {
    try {
      storeFor(graphParam); // registry validation — unknown graph is a client error
    } catch {
      sendJson(res, 400, { error: `unknown graph '${graphParam}'` });
      return;
    }
  }
  const filters: SearchFilters = {
    person: params.get("person") || undefined,
    type: params.get("type") || undefined,
    team: params.get("team") || undefined,
    tag: params.get("tag") || undefined,
    since: params.get("since") || undefined,
    until: params.get("until") || undefined,
    graph: graphParam || undefined,
  };
  const deep = params.get("deep") === "1" || params.get("deep") === "true";
  const k = Number(params.get("k")) || (deep ? 40 : 8);
  const hits = await search(queries, filters, k, { deep });
  sendJson(res, 200, {
    query: queries.join(" | "),
    hits: hits.map((h) => ({ id: h.entry.id, score: h.score, bestChunk: h.bestChunk })),
  });
}

async function apiConnectors(res: ServerResponse): Promise<void> {
  const [files, state] = await Promise.all([loadConnectors(), loadConnectorState()]);
  const connectors = files.map((c) => ({
    name: c.name,
    origin: c.origin,
    path: relConnector(c.path),
    enabled: c.fm?.enabled ?? false,
    source_id_scheme: c.fm?.source_id_scheme,
    fetch: c.fm?.fetch,
    last_pulled: state[c.name]?.last_pulled,
    last_captured: state[c.name]?.last_captured,
    body: c.body,
    raw: c.raw,
    ...(c.error ? { error: c.error } : {}),
  }));
  sendJson(res, 200, { connectors });
}

async function apiMaintenance(res: ServerResponse): Promise<void> {
  sendJson(res, 200, await getMaintenanceSnapshot());
}

async function readBody(req: IncomingMessage, maxBytes = 256 * 1024): Promise<string> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const c of req) {
    size += (c as Buffer).length;
    if (size > maxBytes) throw Object.assign(new Error("body too large"), { status: 413 });
    chunks.push(c as Buffer);
  }
  return Buffer.concat(chunks).toString("utf8");
}

// Names are validated against this shape and the path is built from the name
// alone — no request-supplied path ever reaches the filesystem.
/** Lower-kebab stem of a connector or source file; also the on-disk filename. */
const FILE_NAME = /^[a-z0-9][a-z0-9-]*$/;

async function apiPutConnector(
  req: IncomingMessage,
  res: ServerResponse,
  name: string,
): Promise<void> {
  let raw: string;
  try {
    raw = await readBody(req);
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 500, {
      error: err instanceof Error ? err.message : String(err),
    });
    return;
  }
  if (!raw.trim()) {
    sendJson(res, 400, { error: "empty body — send the full connector file text" });
    return;
  }
  try {
    await writeConnector(name, raw);
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
    return;
  }
  sendJson(res, 200, { ok: true, name });
}

/**
 * Reference sources — the same two-layer template/override files as
 * connectors, listed with their lookup contract. No lookup is ever executed
 * here: running one means running a shell command on an HTTP request, which
 * this server has no Origin check to defend (see the design doc).
 */
async function apiSources(res: ServerResponse): Promise<void> {
  const files = await loadSources();
  const sources = files.map((s) => ({
    name: s.name,
    kind: s.fm?.kind,
    origin: s.origin,
    path: relSource(s.path),
    enabled: s.fm?.enabled ?? false,
    lookup: s.fm?.lookup,
    body: s.body,
    raw: s.raw,
    ...(s.error ? { error: s.error } : {}),
  }));
  sendJson(res, 200, { sources });
}

async function apiPutSource(req: IncomingMessage, res: ServerResponse, name: string): Promise<void> {
  let raw: string;
  try {
    raw = await readBody(req);
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 500, {
      error: err instanceof Error ? err.message : String(err),
    });
    return;
  }
  if (!raw.trim()) {
    sendJson(res, 400, { error: "empty body — send the full source file text" });
    return;
  }
  try {
    // saveSource holds the one-enabled rule, so a raw save can't quietly
    // leave two sources looking active when only one is ever consulted.
    const { path, disabled } = await saveSource(name, raw);
    sendJson(res, 200, { ok: true, name, path: relSource(path), disabled });
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

/**
 * Enable/disable toggle. The flip happens in `setSourceEnabled` rather than by
 * rewriting text in the browser, so the file keeps its command and guidance and
 * goes through the one validation path. Writes a file; runs no lookup.
 */
async function apiSetSourceEnabled(req: IncomingMessage, res: ServerResponse, name: string): Promise<void> {
  let body: unknown;
  try {
    body = JSON.parse(await readBody(req));
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
    return;
  }
  const enabled = (body as { enabled?: unknown } | null)?.enabled;
  if (typeof enabled !== "boolean") {
    sendJson(res, 400, { error: "body must be {\"enabled\": true|false}" });
    return;
  }
  try {
    const { path, disabled } = await setSourceEnabled(name, enabled);
    // Return the file as written: the detail screen's editor holds the text
    // from before the toggle, and saving that back would undo it.
    const raw = (await loadSources()).find((s) => s.name === name)?.raw;
    sendJson(res, 200, { ok: true, name, enabled, path: relSource(path), raw, disabled });
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

const GRAPH_SLUG = /^[a-z0-9][a-z0-9-]*$/;
/** Route segments under /api/graphs/ that are NOT graph slugs. */
const RESERVED_GRAPH_ROUTES = new Set(["rules"]);

async function apiGraphs(res: ServerResponse): Promise<void> {
  const catalog = await openCatalogOr503(res);
  if (!catalog) return;
  const graphs = [];
  for (const store of listGraphStores()) {
    const manifest = store.graph === DEFAULT_GRAPH ? null : await loadGraphManifest(store);
    graphs.push({
      slug: store.graph,
      name: manifest?.fm?.display_name ?? store.graph,
      description: manifest?.body?.split("\n")[0] ?? "",
      entryCount: (await catalog.filter({ graph: store.graph })).length,
      dir: relative(ROOT, store.dir),
      builtin: store.graph === DEFAULT_GRAPH,
      ...(manifest?.error ? { error: manifest.error } : {}),
    });
  }
  sendJson(res, 200, { graphs });
}

async function apiCreateGraph(req: IncomingMessage, res: ServerResponse): Promise<void> {
  let data: Record<string, unknown>;
  try {
    data = (JSON.parse((await readBody(req, 32 * 1024)) || "{}") ?? {}) as Record<string, unknown>;
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 400, {
      error: err instanceof Error ? err.message : "invalid JSON body",
    });
    return;
  }
  const slug = typeof data.slug === "string" ? data.slug : "";
  if (!slug) {
    sendJson(res, 400, { error: "slug is required" });
    return;
  }
  if (data.confirm !== true) {
    sendJson(res, 400, { error: "graph creation requires confirm: true" });
    return;
  }
  try {
    const store = await createGraph({
      slug,
      displayName: typeof data.name === "string" ? data.name : undefined,
      description: typeof data.description === "string" ? data.description : undefined,
    });
    invalidateStoreCache();
    sendJson(res, 200, { ok: true, slug: store.graph, path: relative(ROOT, store.manifestPath) });
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

async function apiGraphManifest(res: ServerResponse, slug: string): Promise<void> {
  let store;
  try {
    store = storeFor(slug);
  } catch {
    sendJson(res, 404, { error: `unknown graph '${slug}'` });
    return;
  }
  const catalog = await openCatalogOr503(res);
  if (!catalog) return;
  const manifest = await loadGraphManifest(store);
  sendJson(res, 200, {
    slug,
    path: relative(ROOT, store.manifestPath),
    entryCount: (await catalog.filter({ graph: slug })).length,
    raw: manifest?.raw ?? "",
    body: manifest?.body,
    display_name: manifest?.fm?.display_name,
    ...(manifest?.error ? { error: manifest.error } : {}),
  });
}

async function apiPutGraphManifest(req: IncomingMessage, res: ServerResponse, slug: string): Promise<void> {
  let raw: string;
  try {
    raw = await readBody(req);
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 500, {
      error: err instanceof Error ? err.message : String(err),
    });
    return;
  }
  if (!raw.trim()) {
    sendJson(res, 400, { error: "empty body — send the full GRAPH.md text" });
    return;
  }
  try {
    await writeGraphManifest(slug, raw);
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
    return;
  }
  sendJson(res, 200, { ok: true, slug });
}

async function apiDeleteGraph(req: IncomingMessage, res: ServerResponse, slug: string): Promise<void> {
  let data: Record<string, unknown>;
  try {
    data = (JSON.parse((await readBody(req, 32 * 1024)) || "{}") ?? {}) as Record<string, unknown>;
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 400, {
      error: err instanceof Error ? err.message : "invalid JSON body",
    });
    return;
  }
  if (data.confirm !== true) {
    sendJson(res, 400, { error: "graph deletion is permanent and requires confirm: true" });
    return;
  }
  try {
    const { deleteGraph } = await import("./membership.js");
    const result = await deleteGraph(slug);
    sendJson(res, result.deleted ? 200 : 409, result);
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

async function apiGetRules(res: ServerResponse): Promise<void> {
  try {
    sendJson(res, 200, { rules: await readRules() });
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

function parseRulesBody(data: Record<string, unknown>): GraphRule[] | undefined {
  return Array.isArray(data.rules) ? (data.rules as GraphRule[]) : undefined;
}

async function apiPutRules(req: IncomingMessage, res: ServerResponse): Promise<void> {
  let data: Record<string, unknown>;
  try {
    data = (JSON.parse((await readBody(req, 64 * 1024)) || "{}") ?? {}) as Record<string, unknown>;
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 400, {
      error: err instanceof Error ? err.message : "invalid JSON body",
    });
    return;
  }
  const rules = parseRulesBody(data);
  if (!rules) {
    sendJson(res, 400, { error: "rules[] is required" });
    return;
  }
  try {
    await writeRules(rules);
    sendJson(res, 200, { ok: true, count: rules.length });
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

async function apiApplyRules(req: IncomingMessage, res: ServerResponse): Promise<void> {
  let data: Record<string, unknown>;
  try {
    data = (JSON.parse((await readBody(req, 64 * 1024)) || "{}") ?? {}) as Record<string, unknown>;
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 400, {
      error: err instanceof Error ? err.message : "invalid JSON body",
    });
    return;
  }
  const dryRun = data.dryRun !== false;
  if (!dryRun && data.confirm !== true) {
    sendJson(res, 400, { error: "confirmed rule application requires confirm: true" });
    return;
  }
  const rules = parseRulesBody(data);
  try {
    if (rules && !dryRun) await writeRules(rules); // persist alongside a confirmed apply
    const report = await enqueueRules({ dryRun, ...(rules ? { rules } : {}) });
    sendJson(res, 200, { dryRun, ...report });
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

/**
 * Review-queue endpoints. `/api/queue*` is a sibling of `/api/graphs*` rather
 * than nested under it, so it has no interaction with that prefix's
 * catch-all slug branch. (The UI hash `#/graphs/queue` needs its own
 * reservation; that is `RESERVED_SLUGS` in graphs.ts, the way `rules` already
 * works.)
 *
 * Every mutation needs `confirm: true`. Approving is the only write in this
 * server that puts something into a store whose purpose is to be handed to
 * other people, so it gets the same gate as graph creation and deletion.
 */

/** Map the queue module's typed errors onto status codes — never by message. */
async function queueError(res: ServerResponse, err: unknown): Promise<void> {
  const q = await import("./graph-queue.js");
  if (err instanceof q.UnknownGraphError) {
    sendJson(res, 404, { error: err.message });
  } else if (err instanceof q.UnknownCandidateError) {
    sendJson(res, 404, { error: err.message });
  } else if (err instanceof q.BlockedCandidateError) {
    sendJson(res, 409, { error: err.message, blockedBy: err.blockedBy });
  } else if (err instanceof q.StaleSummaryError) {
    sendJson(res, 409, { error: err.message, stale: true });
  } else {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

async function apiQueue(res: ServerResponse, graph?: string): Promise<void> {
  if (graph === DEFAULT_GRAPH) {
    sendJson(res, 400, { error: "the default graph is every entry's home — it has no review queue" });
    return;
  }
  const catalog = await openCatalogOr503(res);
  if (!catalog) return;
  try {
    if (graph) storeFor(graph); // registry validation before we build a view
  } catch {
    sendJson(res, 404, { error: `unknown graph '${graph}'` });
    return;
  }
  const { queueView } = await import("./graph-queue.js");
  const view = await queueView(graph ? { graph } : {});
  sendJson(res, 200, {
    ...view,
    rows: view.rows.map((r) => ({ ...r, path: relative(ROOT, r.path) })),
  });
}

async function apiQueueApprove(req: IncomingMessage, res: ServerResponse, graph: string): Promise<void> {
  let data: Record<string, unknown>;
  try {
    data = (JSON.parse((await readBody(req, 32 * 1024)) || "{}") ?? {}) as Record<string, unknown>;
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 400, {
      error: err instanceof Error ? err.message : "invalid JSON body",
    });
    return;
  }
  if (data.confirm !== true) {
    sendJson(res, 400, { error: "publishing into a shared graph requires confirm: true" });
    return;
  }
  const id = typeof data.id === "string" ? data.id : "";
  if (!id) {
    sendJson(res, 400, { error: "id is required" });
    return;
  }
  const variant = data.variant === "summary" ? "summary" : "raw";
  try {
    const { approveCandidate } = await import("./graph-queue.js");
    const result = await approveCandidate({ id, graph, variant });
    sendJson(res, 200, { ...result, path: relative(ROOT, result.path) });
  } catch (err) {
    await queueError(res, err);
  }
}

async function apiQueueDismiss(req: IncomingMessage, res: ServerResponse, graph: string): Promise<void> {
  let data: Record<string, unknown>;
  try {
    data = (JSON.parse((await readBody(req, 32 * 1024)) || "{}") ?? {}) as Record<string, unknown>;
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 400, {
      error: err instanceof Error ? err.message : "invalid JSON body",
    });
    return;
  }
  if (data.confirm !== true) {
    sendJson(res, 400, { error: "declining a candidate requires confirm: true" });
    return;
  }
  const id = typeof data.id === "string" ? data.id : "";
  if (!id) {
    sendJson(res, 400, { error: "id is required" });
    return;
  }
  try {
    const { dismissCandidate } = await import("./graph-queue.js");
    await dismissCandidate({
      id,
      graph,
      ...(typeof data.reason === "string" && data.reason ? { reason: data.reason } : {}),
    });
    sendJson(res, 200, { dismissed: true, id, graph });
  } catch (err) {
    await queueError(res, err);
  }
}

/**
 * Queue a blocked candidate's blocker, so the user can clear a blockage from
 * the card rather than dropping to the CLI. It proposes — it does not approve.
 */
async function apiQueueEnqueue(req: IncomingMessage, res: ServerResponse, graph: string): Promise<void> {
  let data: Record<string, unknown>;
  try {
    data = (JSON.parse((await readBody(req, 32 * 1024)) || "{}") ?? {}) as Record<string, unknown>;
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 400, {
      error: err instanceof Error ? err.message : "invalid JSON body",
    });
    return;
  }
  if (data.confirm !== true) {
    sendJson(res, 400, { error: "queueing a candidate requires confirm: true" });
    return;
  }
  const id = typeof data.id === "string" ? data.id : "";
  if (!id) {
    sendJson(res, 400, { error: "id is required" });
    return;
  }
  try {
    const { enqueue } = await import("./graph-queue.js");
    const because = typeof data.becauseOf === "string" ? data.becauseOf : "";
    const result = await enqueue({
      id,
      graph,
      reason: because
        ? `needed in '${graph}' before '${because}' can join — it is referenced by it`
        : `queued from the review screen`,
      proposedBy: "review",
    });
    if (!result.queued) {
      sendJson(res, 409, { error: result.refusal ?? "could not be queued" });
      return;
    }
    sendJson(res, 200, result);
  } catch (err) {
    await queueError(res, err);
  }
}

function slugKind(value: unknown): SlugKind | null {
  return value === "person" || value === "team" || value === "tag" ? value : null;
}

async function apiRunMaintenance(res: ServerResponse): Promise<void> {
  const started = await launchMaintenanceRun(log);
  sendJson(res, started ? 202 : 200, await getMaintenanceSnapshot());
}

async function apiMergeSlugs(req: IncomingMessage, res: ServerResponse): Promise<void> {
  let raw: string;
  try {
    raw = await readBody(req, 32 * 1024);
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 500, {
      error: err instanceof Error ? err.message : String(err),
    });
    return;
  }
  let body: unknown;
  try {
    body = JSON.parse(raw || "{}");
  } catch {
    sendJson(res, 400, { error: "invalid JSON body" });
    return;
  }
  if (!body || typeof body !== "object") {
    sendJson(res, 400, { error: "expected JSON object" });
    return;
  }
  const data = body as Record<string, unknown>;
  const kind = slugKind(data.kind);
  const from = typeof data.from === "string" ? data.from : "";
  const to = typeof data.to === "string" ? data.to : "";
  const dryRun = data.dryRun !== false;
  const confirm = data.confirm === true;
  if (!kind || !from || !to) {
    sendJson(res, 400, { error: "kind, from, and to are required" });
    return;
  }
  if (!dryRun && !confirm) {
    sendJson(res, 400, { error: "confirmed merges require confirm: true" });
    return;
  }
  try {
    const result = await mergeSlugs({
      kind,
      from,
      to,
      dryRun,
      createTarget: data.createTarget === true,
    });
    sendJson(res, 200, result);
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

async function apiChainLink(req: IncomingMessage, res: ServerResponse): Promise<void> {
  let raw: string;
  try {
    raw = await readBody(req, 32 * 1024);
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 500, {
      error: err instanceof Error ? err.message : String(err),
    });
    return;
  }
  let body: unknown;
  try {
    body = JSON.parse(raw || "{}");
  } catch {
    sendJson(res, 400, { error: "invalid JSON body" });
    return;
  }
  const data = (body ?? {}) as Record<string, unknown>;
  const laterId = typeof data.laterId === "string" ? data.laterId : "";
  const follows = Array.isArray(data.follows) ? data.follows.filter((x): x is string => typeof x === "string" && x.length > 0) : [];
  if (!laterId || follows.length === 0) {
    sendJson(res, 400, { error: "laterId and follows[] are required" });
    return;
  }
  if (data.confirm !== true) {
    sendJson(res, 400, { error: "links require confirm: true" });
    return;
  }
  try {
    sendJson(res, 200, await applyChainLink({ laterId, follows }));
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

async function apiDismissSlugMerge(req: IncomingMessage, res: ServerResponse): Promise<void> {
  let data: Record<string, unknown>;
  try {
    data = (JSON.parse((await readBody(req, 32 * 1024)) || "{}") ?? {}) as Record<string, unknown>;
  } catch (err) {
    sendJson(res, (err as { status?: number }).status ?? 400, {
      error: err instanceof Error ? err.message : "invalid JSON body",
    });
    return;
  }
  const kind = slugKind(data.kind);
  const from = typeof data.from === "string" ? data.from : "";
  const to = typeof data.to === "string" ? data.to : "";
  if (!kind || !from || !to) {
    sendJson(res, 400, { error: "kind, from, and to are required" });
    return;
  }
  try {
    sendJson(res, 200, { ok: true, audit: await dismissSlugSuggestion(kind, from, to) });
  } catch (err) {
    sendJson(res, 400, { error: err instanceof Error ? err.message : String(err) });
  }
}

const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1", "[::1]"]);

function isLoopbackHost(value: string | undefined): boolean {
  if (!value) return false;
  // `new URL` gives us host-vs-port splitting that also handles [::1]:4664.
  try {
    return LOOPBACK_HOSTS.has(new URL(`http://${value}`).hostname);
  } catch {
    return false;
  }
}

/**
 * Does this request carry a loopback `Host`? Required of EVERY request, read
 * or write, because this is the anti-DNS-rebinding control and reads are the
 * juicier target: `/api/data` returns every entry in the store, private graph
 * included, with full bodies.
 *
 * Binding 127.0.0.1 does not help here. An attacker's page rebinds its own
 * hostname to 127.0.0.1, the browser then treats the response as same-origin
 * with THAT hostname — so CORS never applies and the page can read the
 * answer. What the attacker cannot do is forge the `Host` header: it still
 * says the hostname the browser dialed. Exported for unit tests.
 */
export function isLoopbackRequest(headers: { host?: string }): boolean {
  return isLoopbackHost(headers.host);
}

/**
 * Guard for state-changing requests: loopback `Host` (above) AND a loopback
 * `Origin` when the browser sends one. A cross-origin write is never
 * legitimate here — the only client is the UI this server itself serves.
 * Matters most for the review queue, whose approve endpoint is the one write
 * that publishes into a shareable store.
 *
 * `Origin` is absent on non-browser clients (curl, the test harness) and on
 * some same-origin navigations, so an absent Origin passes; a present one must
 * be loopback. Exported for unit tests.
 */
export function isLoopbackWrite(headers: { origin?: string; host?: string }): boolean {
  if (!isLoopbackHost(headers.host)) return false;
  const origin = headers.origin;
  // "null" is what a sandboxed iframe or a file:// page sends — not same-origin.
  if (origin === undefined || origin === "") return true;
  if (origin === "null") return false;
  try {
    return LOOPBACK_HOSTS.has(new URL(origin).hostname);
  } catch {
    return false;
  }
}

function openBrowser(url: string): void {
  const cmd =
    process.platform === "darwin" ? "open" : process.platform === "win32" ? "start" : "xdg-open";
  spawn(cmd, [url], { detached: true, stdio: "ignore", shell: process.platform === "win32" }).unref();
}

export function startServer(opts: { port: number; open: boolean }): Promise<never> {
  const server = createServer(async (req, res) => {
    const start = performance.now();
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    res.on("finish", () => {
      const durationMs = Math.round(performance.now() - start);
      const thresholdMs = slowRequestMs();
      if (res.statusCode >= 500) {
        log("error", "request", {
          method: req.method,
          path: url.pathname,
          status: res.statusCode,
          duration_ms: durationMs,
        });
      } else if (res.statusCode >= 400 || durationMs >= thresholdMs) {
        log("warn", "request", {
          method: req.method,
          path: url.pathname,
          status: res.statusCode,
          duration_ms: durationMs,
        });
      }
    });
    try {
      const method = req.method ?? "GET";
      // Reads first: a rebound hostname can read /api/data, which is the whole
      // private store. Nothing legitimate reaches this server under any other
      // Host, so refuse before any handler runs.
      if (!isLoopbackRequest(req.headers)) {
        log("warn", "non-loopback host refused", {
          method,
          path: url.pathname,
          host: req.headers.host,
        });
        sendJson(res, 403, { error: "this server answers only on loopback" });
        return;
      }
      if (method !== "GET" && method !== "HEAD" && !isLoopbackWrite(req.headers)) {
        log("warn", "cross-origin write refused", {
          method,
          path: url.pathname,
          origin: req.headers.origin,
        });
        sendJson(res, 403, { error: "cross-origin writes are not allowed" });
        return;
      }
      const asset = STATIC[url.pathname];
      if (asset) {
        const body = await readFile(join(UI_DIR, asset.file));
        res.writeHead(200, { "Content-Type": asset.mime, "Cache-Control": "no-store" });
        res.end(body);
      } else if (url.pathname === "/api/data") {
        await apiData(res);
      } else if (url.pathname === "/api/search") {
        await apiSearch(res, url.searchParams);
      } else if (url.pathname === "/api/connectors") {
        if (req.method === "GET") await apiConnectors(res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/graphs") {
        if (req.method === "GET") await apiGraphs(res);
        else if (req.method === "POST") await apiCreateGraph(req, res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/graphs/rules/apply") {
        if (req.method === "POST") await apiApplyRules(req, res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/graphs/rules") {
        if (req.method === "GET") await apiGetRules(res);
        else if (req.method === "PUT") await apiPutRules(req, res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname.startsWith("/api/graphs/")) {
        const slug = url.pathname.slice("/api/graphs/".length);
        if (!GRAPH_SLUG.test(slug) || RESERVED_GRAPH_ROUTES.has(slug)) sendJson(res, 404, { error: "not found" });
        else if (req.method === "GET") await apiGraphManifest(res, slug);
        else if (req.method === "PUT") await apiPutGraphManifest(req, res, slug);
        else if (req.method === "DELETE") await apiDeleteGraph(req, res, slug);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/queue") {
        if (req.method === "GET") await apiQueue(res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname.startsWith("/api/queue/")) {
        // Exact-segment parse, not a prefix test: a graph slugged
        // `queue-archive` must not be swallowed by `startsWith`.
        const rest = url.pathname.slice("/api/queue/".length);
        const slash = rest.indexOf("/");
        const slug = slash === -1 ? rest : rest.slice(0, slash);
        const action = slash === -1 ? "" : rest.slice(slash + 1);
        if (!GRAPH_SLUG.test(slug)) sendJson(res, 404, { error: "not found" });
        else if (action === "" && req.method === "GET") await apiQueue(res, slug);
        else if (action === "approve" && req.method === "POST") await apiQueueApprove(req, res, slug);
        else if (action === "dismiss" && req.method === "POST") await apiQueueDismiss(req, res, slug);
        else if (action === "enqueue" && req.method === "POST") await apiQueueEnqueue(req, res, slug);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/maintenance") {
        if (req.method === "GET") await apiMaintenance(res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/maintenance/run") {
        if (req.method === "POST") await apiRunMaintenance(res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/maintenance/slugs/merge") {
        if (req.method === "POST") await apiMergeSlugs(req, res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/maintenance/slugs/dismiss") {
        if (req.method === "POST") await apiDismissSlugMerge(req, res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/maintenance/link") {
        if (req.method === "POST") await apiChainLink(req, res);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname === "/api/sources") {
        await apiSources(res);
      } else if (url.pathname.startsWith("/api/sources/")) {
        const rest = url.pathname.slice("/api/sources/".length);
        const toggling = rest.endsWith("/enabled");
        const name = toggling ? rest.slice(0, -"/enabled".length) : rest;
        if (!FILE_NAME.test(name)) sendJson(res, 404, { error: "not found" });
        else if (toggling && req.method === "POST") await apiSetSourceEnabled(req, res, name);
        else if (!toggling && req.method === "PUT") await apiPutSource(req, res, name);
        else sendJson(res, 405, { error: "method not allowed" });
      } else if (url.pathname.startsWith("/api/connectors/")) {
        const name = url.pathname.slice("/api/connectors/".length);
        if (!FILE_NAME.test(name)) sendJson(res, 404, { error: "not found" });
        else if (req.method === "PUT") await apiPutConnector(req, res, name);
        else sendJson(res, 405, { error: "method not allowed" });
      } else {
        sendJson(res, 404, { error: "not found" });
      }
    } catch (err) {
      logError("request failed", err, { method: req.method, path: url.pathname });
      sendJson(res, 500, { error: err instanceof Error ? err.message : String(err) });
    }
  });

  return new Promise<never>((_, reject) => {
    server.on("error", (err: NodeJS.ErrnoException) => {
      log("error", "server error", {
        port: opts.port,
        code: err.code,
        error: err.message,
      });
      if (err.code === "EADDRINUSE") {
        reject(new Error(`port ${opts.port} is already in use — try \`memory ui --port <N>\``));
      } else {
        reject(err);
      }
    });
    server.listen(opts.port, "127.0.0.1", () => {
      const url = `http://127.0.0.1:${opts.port}`;
      log("info", "server started", { url });
      // Pre-load the embedder so the first real semantic query is instant.
      indexStatus()
        .then((s) => (s.chunkRows > 0 ? search(["warmup"], {}, 1) : undefined))
        .catch((err) =>
          log("warn", "warmup failed", { error: err instanceof Error ? err.message : String(err) }),
        );
      startMaintenanceScheduler(log);
      if (opts.open) openBrowser(url);
    });
  });
}
