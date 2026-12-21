# Concepts

Personal Memory separates durable content from derived search state. The
durable content is Markdown you could read with `cat` and keep if this project
disappeared. Everything else — vectors, lexical tables, catalogs — is
rebuildable from it.

## On disk

```text
memory/entries/YYYY/MM/<id>.md     the DEFAULT graph — every capture lands here
memory/summaries/<id>.md           additive summaries written by `digest`
memory-graphs/<slug>/entries/...   one directory per named SHARED graph
.index/                            rebuildable search artifacts
connectors/<name>.md               public connector templates
memory/connectors/<name>.md        private connector overrides (gitignored)
sources/<name>.md                  public reference-source templates
memory/sources/<name>.md           private reference-source overrides (gitignored)
```

Both `memory/` and `memory-graphs/` are ignored by the main repository and
versioned in their own nested git repos, so a `git pull` on the project can
never touch an entry.

## Entries

Each entry is Markdown with validated YAML frontmatter:

```yaml
id: 2026-06-28-acme-kickoff
date: 2026-06-28
type: meeting
title: Kickoff with Acme
people: [jane-doe, john-smith]
teams: [platform-team]
tags: [roadmap, partnership]
source_ids: [slack:C0123ABCD:1700000000.0012]
follows: [2026-06-20-acme-partnership-pending]
due: 2026-07-03
```

`id` is derived from the date and title. `source_ids` is what makes re-ingesting
the same Slack thread or email idempotent. `people`, `teams` and `tags` are
slugs, and reusing an existing slug matters more than picking a pretty one —
`memory slugs list` shows the vocabulary in use. `due` is optional and applies
only to `todo` and `pending-decision` entries. A key this version does not know
is kept as read and written back by every rewrite, so a field added by a newer
version survives an older one; known keys are validated as strictly as ever.
An unquoted date in such a key comes back as the same date (`2026-07-01`), a
timestamp as its ISO string. YAML reads some other unquoted values before the
store sees them (`0755` is the number 493), so quote those. `memory index` names
every unknown key it kept, with its entry count, so a typo (`folows`) stays
visible.

Entries are append-only in spirit: you refresh one in place when the same
source says more, and you log a *new* linked entry when the situation changes.

## Graphs

The store is one default graph plus any number of named shared graphs.

- **`memory/` is the default graph.** It is secret, local-only, and the home of
  every capture. If you never create another graph, everything lives here and
  nothing about graphs ever comes up.
- **`memory-graphs/<slug>/` is a named shared graph.** Each is a physically
  separate store with its own nested git repo and a `GRAPH.md` manifest whose
  body states that graph's eligibility criteria. None ship built-in; you create
  them with `memory graphs create <slug>` or the UI's Graphs screen.

One memory can be a member of several graphs. The CLI materializes
byte-identical copies and keeps them in sync on every later update, with the
default graph always the home.

There is one deliberate exception. A shared copy may carry a **declared
variant** — a redaction or condensation you approved in the review queue,
published in place of the entry's own words. The copy keeps the entry's id,
date, title and every reference; only the body differs, and it records
`variant_of_hash`, the home body's hash at the moment you approved it. That
is what separates an approved variant from drift: `graphs sync` leaves it
alone instead of repairing it from the home. Edit the private entry later and
the variant does not change — it goes *stale*, and comes back for review so
you decide what the shared graph should say next. Only the body can be
redacted, so an entry whose **title** gives it away belongs nowhere but your
private store.

![The Manage Graphs screen listing the default graph and one named shared graph, with distribution rules below](assets/ui-graphs.png)

**Every capture lands in the default graph, and nothing leaves it on its
own.** Three things can *propose* that a memory belongs in a shared graph:

1. **Standing distribution rules** — per tag or per type, configured on the
   Graphs screen and previewed with `memory rules apply --dry-run`. A rule
   decides what is worth putting in front of you, not what gets shared.
2. **A sweep routine** — Claude or Codex reading your recent memories against
   a graph's `GRAPH.md` criteria and proposing the ones that fit, with its
   reasoning attached.
3. **An explicit request** — "log this to the platform-team graph", which
   captures the memory privately and queues it for that graph.

All three end in the same place: that graph's **review queue**. Each graph
has its own, with its own progress, and you work through them one entry at a
time — on the Manage Graphs screen, or in chat, or with `memory queue`. The
copy happens when you approve it and not before.

A candidate carries whoever proposed it and why. When the substance belongs
in the graph but the exact words do not, the proposal can also carry a
redaction to publish instead; approving that is a separate, explicit choice
from approving the entry's own wording.

Declining is remembered. A dismissed candidate stays out of that graph's
queue until the entry itself changes — then it is worth a second look, so it
comes back.

### Containment

A shared graph is self-contained: **an entry in it may only reference fellow
members.** This is enforced at write time, not by convention. Copying an entry
whose `follows` target is not yet a member fails and names the ids to copy
first:

```text
✗ 2026-04-02-payments-pipeline-will-run-on-kafka references entries not in
  'platform-team': 2026-03-04-queue-technology-for-the-payments-pipeline-kafka-vs-rabbitmq
  copy those first: copy <id> --to platform-team
```

That is what makes a shared graph safe to hand over: there is no dangling
pointer back into material you kept. Recall spans every graph by default and
labels shared memberships; `--graph <name>` scopes to one graph and never falls
back to another.

Wrong placements are fixed with `copy` and `move`, never by moving files.

## Timeline chains

The optional `follows` field links an entry to the earlier entries it develops
or settles, forming a chain per evolving matter. Everything else is derived at
read time, so there is nothing to keep in sync:

- Recall and query hits carry chain context. Stale members are annotated
  `⤷ superseded by: <id>`, still-current members with later additions get
  `↳ extended by: <id>`, and pending decisions and todos report `status: open`,
  `status: resolved by <id>`, or a stated outcome such as `status: done by <id>`
  — in `--format json` too.
- Ranking gets a mild recency boost (at most +2%, decaying over roughly three
  months), so newer entries win near-ties without burying strong older matches.
- A successor of the same type supersedes; a decision closing an open item
  resolves it; a meeting after a decision merely *extends* it and the decision
  stays current.
- A pending decision or todo is resolved only by a follower that supersedes it
  directly (a decision, note, todo, event or achievement). A meeting, summary
  or pending item after it — and anything that follows only those — leaves it
  open. Its `resolvedBy` is that direct closer: in pending → note → decision
  it reports the note.
- The writer can state the outcome instead of leaving it to the types (see
  below). A stated outcome always wins.
- `memory maintenance` reports **dangling links** — a `follows` pointing at an
  id that no longer exists — so a broken chain never goes unnoticed.
- The UI shows each chained entry's full timeline in its detail panel, and the
  graph view draws chains as dashed edges.

![Entry detail showing a timeline from pending-decision to the decision that settled it](assets/ui-chain.png)

The practical effect: an old snapshot cannot masquerade as the current state.

### Stated outcomes: `closes`, `drops`, `replaces`

`follows` says two entries are related; it can't say whether a todo was done,
dropped, or handed over. Three optional fields on the *later* entry say it,
each a list of earlier `todo` or `pending-decision` ids:

| Field | CLI | The earlier item | Its status |
|---|---|---|---|
| `closes` | `--closes <id,…>` | was done | `done` |
| `drops` | `--drops <id,…>` | was dropped, or is no longer needed | `dropped` |
| `replaces` | `--replaces <id,…>` | was carried over to this entry | `carried-over` |

```bash
memory add --type note --title "Done: send the readout" --closes 2026-06-20-send-readout --body "…"
memory add --type todo --title "Send the readout next week" --replaces 2026-06-20-send-readout --body "…"
memory add --type decision --title "Going with vendor A" --closes 2026-06-18-pick-vendor --body "…"
```

- **Each id also lands in `follows`.** The CLI writes both, so timelines and
  chain views see the link, and so does a version that keeps unknown
  frontmatter keys but doesn't know these fields: it reads the plain `follows`
  and applies the type rule (a note after a todo still closes it). A version
  that neither knows these fields nor keeps unknown keys refuses the whole
  entry — see the upgrade note below.
- **A stated outcome wins.** The item's status becomes `resolved`, with
  `resolution` set to `done`, `dropped` or `carried-over` and `resolvedBy` the
  entry that holds the field — whatever the two types are. If several
  followers state one, the newest decides.
- **A stating entry settles only what it names.** A follower that carries any
  of the three fields does not also close its other plain `follows` targets
  through the type rule; those are only extended.
- **Entries with no stated outcome keep the type rule above.** Nothing is
  migrated; `status: resolved` alone means "closed by inference".
- **`carried-over` belongs to the old item.** The entry that `replaces` it is
  a separate item with its own status (a new todo starts open).
- `closes` and `drops` work on pending decisions too: a decision that settles
  one should say `--closes`.
- The write guards for `follows` apply to each field under its own flag:
  targets must exist, must not be newer, and must not create a cycle. A
  target must also be a todo or pending-decision, and one entry gives an item
  one outcome: the same id in two fields is refused on `--update` too, and in
  hand-written frontmatter it is invalid like any other schema error.
- An item that has a stated outcome can't be retyped out of the open types
  (`add --update <id> --type note` is refused; todo ↔ pending-decision is
  fine).
- Containment (copy, move, sync, the review queue) checks all three fields as
  well as `follows` and `sources`.
- `memory unlink <id> --follows <x>` removes a stated outcome for `x` along
  with the link. If that leaves the entry with no stated outcome, its other
  plain `follows` fall back to the type rule; `unlink` prints a `⚠` line for
  any item whose status changes that way.
- States like "lapsed" or "not an action" are deliberately not here: they are
  a consumer's reading of an open item, not a fact the writer records.

**Upgrade note.** A version that neither knows these fields nor keeps unknown
frontmatter keys refuses an entry carrying them. Before any writer on a store —
or on a shared graph that travels between people — starts writing them, every
reader and writer should run a version that accepts them: one with these
fields, or one that keeps unknown frontmatter keys. On a version that keeps
unknown keys but doesn't know these fields, `unlink <id> --follows <x>` removes
the `follows` but leaves `closes: [x]` (or `drops` / `replaces`), and a current
version still reads `x` as settled. Unlink again from a current version.

### Roles on an open item: `owner`, `owed_to`, `raised_by`

`people` lists everyone involved in an entry. On a `todo` or
`pending-decision`, three optional fields say who is who:

| Field | CLI | Value |
|---|---|---|
| `owner` | `--owner <slug>` | who does it |
| `owed_to` | `--owed-to <slug>` | who receives it: a person, or one of the entry's teams |
| `raised_by` | `--raised-by <slug>` | who asked for it |

```bash
memory add --type todo --title "Send the readout" --owner ana-levi --owed-to boris-cohen --raised-by boris-cohen --body "…"
memory list --owner ana-levi        # what Ana owes
memory open --owed-to boris-cohen   # what is owed to Boris, still open
```

- `unknown` says the role exists but nobody could tell who. It is never added
  to `people`.
- **Every named role is also in `people`** (a team `owed_to` in `teams`): the
  CLI adds it, so `memory person <slug>`, `--person` and everything else that
  reads `people` keep working. A `slugs merge` of a person or team renames the
  roles that name it.
- `--owner-confidence low` (likewise `--owed-to-confidence`,
  `--raised-by-confidence`) writes `owner_confidence: low` for a role the
  writer inferred. Absent means as stated.
- A role on any other type is refused, and an entry retyped out of the open
  types drops the roles it had. `add --update` merges roles like the other
  fields: a role given again replaces that role, and its confidence with it.
- `open` (text and JSON) and recall show the roles. `list` shows them after
  each row's path only with `--roles`, or with `--owner` / `--owed-to`, so
  existing row parsers, which anchor on the path, keep working.
- Entries without the fields read exactly as before; nothing is migrated.

**Upgrade note.** As for the outcome fields above: a version that keeps unknown
frontmatter keys keeps these too (and still sees every role holder in
`people`); an older version refuses an entry carrying them. Upgrade every
reader of a store or a shared graph before any writer starts writing them.

## Retrieval

The index combines:

- local embeddings via Transformers.js (`Xenova/bge-small-en-v1.5` by default)
- LanceDB for vector search
- persistent BM25 lexical search
- reciprocal rank fusion
- metadata prefilters and source-of-truth validation

`recall` additionally expands your question into several phrasings, fuses them
into one ranking, and — for small candidate sets — guarantees it considered
everything rather than sampling. An optional local cross-encoder rerank
(`--rerank`) adds a second pass.

Indexing embeds in batches of 64, one model call per batch
(`MEMORY_EMBED_BATCH=<n>` to change it), so peak memory stays bounded as the
store grows.

## Connectors

`connectors/<name>.md` files carry fetch config in frontmatter and the
extraction prompt in the body. They are generic templates; a private override
at `memory/connectors/<name>.md` (gitignored) replaces its template entirely.
Personalization — real queries, channel ids, names — belongs only in the
override. `memory connectors` lists and validates what resolved.

Reference sources work the same way and are documented separately in
[reference-sources.md](reference-sources.md).
