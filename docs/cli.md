# CLI reference

Most of the time you talk to an agent and it calls these commands for you. The
CLI is the engine underneath, and it is what you reach for when debugging,
scripting, or checking index and connector health.

Run it as `npx tsx src/cli.ts <command>` (or `npm run memory -- <command>`)
from your clone. `npx tsx src/cli.ts help` always prints the authoritative
list; this page is the narrative version.

## Capture

```text
memory add --title "..." --type <type> [--people a,b] [--teams x,y]
           [--tags a,b] [--date YYYY-MM-DD] [--body "..."]
           [--source-ids slack:C123:1700000000.1,gmail:<thread-id>]
           [--connector raw-capture]
           [--follows <earlier-id,...>] [--due YYYY-MM-DD]
           [--closes <id,...>] [--drops <id,...>] [--replaces <id,...>]
           [--update <id>] [--force-new] [--dup-threshold N]
           [--graph <name>]
```

`--source-ids` is the dedup anchor. Re-capturing the same Slack thread or
email updates that entry in place instead of creating a second one. Without a
source id a near-duplicate guard catches repeats; resolve it with `--update
<id>` (same event) or `--force-new` (genuinely different).

A source id never lets a capture overwrite an entry of another type, except that
a note with no other-type sibling may be retyped. When several entries share the
id they are ordered by (date, id), and with `--type X` the capture picks, in
order: (1) an entry already of type X, refreshed in place; (2) otherwise an open
todo / pending decision, which errors as always (log the outcome with
`--follows`); (3) otherwise a `note`, when every match is a note, retyped to X in
place; (4) otherwise nothing is modified: a new entry of type X is created with
the same source id, which is the link (printing
`↳ <id> is a <type>; not overwriting — created <newid> (<type>)`, naming every
matched entry, or the first five and `+N more`). The new entry
skips the near-duplicate guard against the entries it sits beside, and a taken id
gets the type as a suffix. Without `--type`, matches of mixed types are an error:
pass `--type` or `--update <id>`; several same-type matches update the earliest
by (date, id). This never-overwrite rule applies only when `--type` is given:
an add without `--type` updates a single match in place and keeps its type, as
before.

`--graph` files a new entry into a named graph **and nowhere else** — it leaves
no copy in the default graph. It is reserved for an explicit request; captures
otherwise land in the default graph and gain shared memberships through rules or
promotion, which keep the home copy. See [concepts](concepts.md#graphs).

Entry types:

```text
event, decision, todo, pending-decision, 1on1, hiring, incident,
achievement, feedback, meeting, note, summary
```

## Edit tags

```text
memory tag <id> [--add a,b] [--remove c] [--dry-run]
```

Changes only the entry's `tags` (and `updated`) in every graph copy; title and
body stay as they are. New tags are judged against standing distribution rules
like a capture (candidates are queued, never published); removing a tag never
changes graph memberships.

## Change a title

```text
memory retitle <id> --title "…" [--dry-run]
```

Changes only the entry's `title` (and `updated`) in every graph copy, shared
ones included. The id and file name stay, so links and source references keep
working. An empty title, or one with a line break or any other control
character (tab, U+0085, U+2028, U+2029, C0/C1), is rejected, as are invisible
or direction-spoofing characters (bidi embeddings, overrides and isolates
U+202A-U+202E and U+2066-U+2069, zero-width space U+200B, BOM U+FEFF). LRM,
RLM, ZWJ, ZWNJ and the soft hyphen are allowed. The exact same
title changes nothing and exits 0, so a retry is safe; a difference in
whitespace alone (doubled spaces) is a real change and is applied.

The new title goes to every shared copy as is, with no review, and a title
cannot be redacted. The command prints the copies it touches, and the shared
graphs among them, on a real run as well as on `--dry-run`; run it with
`--dry-run` first if the entry is shared.

A later `memory add` of the same `--source-ids` sets the title back to whatever
that capture passes, so a retitle is undone by the next sweep. When refreshing
an entry from its source, look up the existing entry (by source id, or with
`recall`) and pass its current title (see the log-memory skill's Dedup
section).

## Timeline links

```text
memory link <id> --follows <earlier-id,...>
memory unlink <id> --follows <earlier-id,...>
```

`--follows` records that an entry develops or settles an earlier one. Links are
validated at write time: targets must exist, must not be newer, and cycles are
rejected. Settle an open matter by logging a new linked entry rather than
rewriting the old one. See [timeline chains](concepts.md#timeline-chains).

`add --closes|--drops|--replaces <id,…>` (also with `--update`) states what
happened to earlier todos or pending decisions: done, dropped, or carried over
to this entry. Each id is also written into `follows`, gets the same guards,
and must be a todo or pending-decision. An item with a stated outcome can't be
retyped out of the open types. `unlink` removes the stated outcome together
with the link, and warns (`⚠`) when that changes the status of another item
the entry still follows. See
[stated outcomes](concepts.md#stated-outcomes-closes-drops-replaces).

## Due dates

```text
memory add ... --type todo --due YYYY-MM-DD
memory due <id> <YYYY-MM-DD|none>
```

`--due` is accepted on `todo` and `pending-decision` entries only, and must be a
real calendar date. `memory due` sets it on an existing todo / pending decision
(settled or not) and clears it from any entry, in every graph that holds a copy.
Retyping an entry out of those types drops its due date. A due
date only flags an item as overdue; it never settles it.

## Priority, deferral and dependencies

```text
memory add ... --type todo [--priority 0-4] [--defer-until YYYY-MM-DD]
memory priority <id> <0-4|none>
memory defer <id> <YYYY-MM-DD|none>
memory delegate <id> <ref|none>
memory link <id> --blocked-by a,b | --parent p
memory unlink <id> --blocked-by a | --parent
memory ready [--person X] [--tag T] [--team T] [--graph G] [--limit N] [--format text|json]
```

Five optional fields on `todo` and `pending-decision` entries:

- `priority`: integer 0-4, 0 highest.
- `defer_until`: a real calendar date. The item is deferred before that date and ready on it.
- `blocked_by`: entry ids this item waits on.
- `parent`: one entry id.
- `delegated_to`: a single free reference (a name or ticket). It is not a board card. An agent-board card links to the entry from the card.

They can be set on open types only and cleared from any entry, like `due`. Setters write every graph copy and commit every member store. `add --update` and retyping handle them like `due`: retyping out of the open types drops them. `--priority` and `--defer-until` on `add` are for values the user stated.

`link` and `unlink` take one of `--follows`, `--blocked-by`, `--parent` at a time. `--parent` replaces any existing parent. `link --blocked-by` and `--parent` work only on an item that is itself still open, and require each target to exist, be an open todo or pending decision, and not be the entry itself. (`priority`, `defer` and `delegate` still work on a closed item, like `due`.) A link that would create a cycle is refused. A target may be newer than the entry.

`memory ready` lists open items that can be worked on now. An item is ready when it is open, not deferred, every `blocked_by` target is closed, and its parent chain is not blocked or deferred. A parent is not held by its open children. A blocked or deferred item is never ready, whatever its due date. Dangling or closed `blocked_by` targets do not block.

Order: overdue first (oldest due first), then priority ascending (unset ranks as 2, shown as `P–`), then due date (none last), then oldest `date`, then id.

A hand-edited waits-on cycle makes its members block each other, so none shows as ready. `memory ready` lists every cycle after its rows (`⚠ cycle: …`), and `ready --format json` returns them in its `cycles` key (shape `{items, cycles}`).

Closing a blocker works as usual: log a follower entry with `--closes`, `--drops` or `--replaces`. Its dependants become ready with no write to them.

`memory open` hides deferred items by default. `--include-deferred` shows them, `--deferred` shows only them, `--priority N` matches one priority. Source and phrasing matching (`--source`, quoted phrasings) always sees deferred items, so a settle-by-source-id run never creates a duplicate.

Shared graphs: copies keep all five fields, byte-identical to the home entry. `blocked_by` and `parent` are entry references, so containment applies: a shared copy cannot point at an entry that is not in that graph, nor at one that no longer exists. `copy` and `move` into a shared graph refuse a `blocked_by` or `parent` naming a missing id (unlink it first), `move` out of a graph refuses while a member there still names the entry, and `remove` warns when other entries name the removed id.

## Retrieval

```text
memory recall "<question>" ["<agent phrasing>" ...]
              [--person slug] [--type type] [--team slug] [--tag slug]
              [--since YYYY-MM-DD] [--until YYYY-MM-DD] [--graph G] [-k n]
              [--complete | --complete-if-small | --no-complete]
              [--require-complete] [--no-expand] [--no-cutoff]
              [--rerank | --no-rerank] [--index-slot <name>]
              [--format text|json]

memory query "<question>" ["<alternate phrasing>" ...]
             [--person slug] [--type type] [--team slug] [--tag slug]
             [--since YYYY-MM-DD] [--until YYYY-MM-DD] [-k n] [--deep]

memory list [--person|--type|--team|--tag|--since|--until|--graph|--limit]
memory person <slug> [--graph <name>]
memory open ["<phrasing>" ...] [--source <prefix,...>] [--person X] [--limit N]
            [--overdue | --no-due] [--priority N] [--deferred | --include-deferred]
```

Each quoted positional is a separate phrasing; all of them are fused into one
weighted ranking, together with expansions the CLI generates itself. Two to
four phrasings is the useful range. `recall` defaults to deep candidate pools
and complete-if-small (exhaustive up to 200 candidates); `--require-complete`
makes an incomplete answer an error rather than a warning.

`--graph <name>` scopes to a single graph's members. Without it, recall spans
every graph and labels shared memberships `[<graph>,…]`.

`memory open` lists unresolved todos and pending decisions that a new capture
might settle — pass the confirmed ids to `--closes`, `--drops` or `--replaces`
(or `--follows` for a plain link). Items with a due date show
it, flagged `⚠ overdue` once past; `--overdue` / `--no-due` narrow to those
past due or without a date. Rows also carry `priority`, `defer_until` and `blocked_by`. `--format json` rows carry the entry's `tags` (`[]` when none).

## Graphs

```text
memory graphs [list]
memory graphs create <slug> [--display-name "..."] [--description "..."]
memory graphs sync [--dry-run]
memory graphs delete <slug> --confirm
memory copy <id> --to <graph>
memory move <id> --to <graph>
memory rules [list]
memory rules apply [--dry-run]
memory promote candidates --to <graph>
memory promote dismiss <id> --graph <g>
memory queue [list] [--graph <g>] [--state ready|stale|blocked|all] [--json]
memory queue show <id> --graph <g> [--json]
memory queue add <id> --to <g> --reason "..." [--summary-file <path|->] [--force]
memory queue approve <id> --graph <g> [--summary]
memory queue dismiss <id> --graph <g> [--reason "..."]
memory queue sweep --graph <g> [--through YYYY-MM-DD] [--force]
```

`copy` adds a membership and keeps the default-graph copy; `move` replaces the
entry's whole membership. Both validate containment in each direction: a
shared-graph entry may only reference fellow members, so copying an entry whose
`follows` target is not yet a member fails with the ids you need to copy first.

`graphs delete` is permanent and is blocked while entries exist only in that
graph.

### The review queue

Nothing reaches a shared graph on its own. Standing rules, an explicit
"log this to X", and sweep routines all end at the same place: a queue of
candidates for you to approve one at a time, here or on the Manage Graphs
screen. Each row says who proposed it and why.

`queue add` is what a sweep calls once it has judged an entry against the
graph's `GRAPH.md` criteria. When the substance belongs in the graph but the
wording does not, it can offer a redaction with `--summary-file` — approving
with `--summary` publishes those words instead of the entry's own, and the
shared copy records what it was derived from so `graphs sync` can tell it
apart from drift. Reword the private entry afterwards and the published copy
stays exactly as you approved it, coming back to the queue marked stale.

`queue sweep` records how far a routine has read, so the next run resumes
there instead of re-judging the whole corpus. It refuses to move the
watermark backwards unless you pass `--force`.

Declining is remembered against the entry's current content: a dismissed
candidate stays out until the entry itself changes.

## Summaries and housekeeping

```text
memory digest --person <slug> | --quarter <YYYY-Qn> | --tag <slug> [--graph <name>]
memory remove <id>
memory maintenance [--threshold n]
memory slugs list --kind person|team|tag [--min-count N]
memory slugs merge --kind person|team|tag --from <slug> --to <slug> [--dry-run] [--create-target]
memory slugs propose ...
memory connectors
memory connectors mark-pulled <name> [--at ISO_TIMESTAMP]
memory connectors mark-captured <name> [--at ISO_TIMESTAMP]
memory sources
memory ui [--port n] [--no-open]
```

`memory maintenance` is a read-only report: digest debt, index health, slug
hygiene, dangling timeline links, and which index slots exist.

## Index

```text
memory index [--force|--reembed] [--rebuild] [--optimize [--header-batch N]]
memory index --build [<slot>] [--dry-run] [--force]
memory index --activate <slot|previous>
memory index --prune [--confirm]
memory index slots
```

Rebuild at any time — the index is derived state and nothing in it is a source
of truth:

```bash
npm run memory -- index --rebuild   # rebuild catalog/lexical tables, reuse vectors
rm -rf .index                       # full reset, drops vectors and root sidecars
npm run index -- --force
```

Slot mechanics and when the next-format index is worth switching to are in
[upgrading](upgrading.md#switching-to-the-next-format-index).
