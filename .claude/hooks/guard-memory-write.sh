#!/usr/bin/env bash
# PreToolUse guard for Write/Edit/NotebookEdit/Bash in the personal-memory repo.
#
# Memory entries MUST be created/updated through `npx tsx src/cli.ts add` —
# never hand-written. A manual file under memory/entries/ skips index sync,
# source-id dedup, the near-dup guard, and the auto-commit hook, leaving an
# entry invisible to recall and unversioned. Same for .index/ (rebuildable
# derivative, never hand-edited). Full contract: MEMORY-GUARDRAILS.md.
#
# Allowed and untouched by this guard: every store's summaries/ (Synthesis
# prose after `digest`), memory/connectors/ + memory/routing/ + memory/graphs/
# (private config overrides) — EXCEPT memory/graphs/queue.json, the review
# queue, whose rows carry content hashes that must match the store. Every store's entries/ is protected: memory/
# (private graph) and memory-graphs/<name>/ (each named shared graph), as is
# memory/eval/ (the golden set — written only by `cli.ts eval …`, which
# validates ids and checkpoints the nested repo).

input="$(cat)"

# Do not depend on `jq`: in a sandboxed/mounted environment (cowork VM, container)
# the image may not ship it, and a non-zero exit here is a NON-BLOCKING error —
# the guard would silently allow every write. Fall back to awk, then to raw input.
field() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$input" | jq -r "$1 // \"\"" 2>/dev/null
    return
  fi
  key="$(printf '%s' "$1" | sed 's/.*\.//; s/[^A-Za-z_].*//')"
  printf '%s' "$input" | awk -v key="$key" '
    { s = $0
      k = "\"" key "\":"
      i = index(s, k); if (i == 0) exit
      s = substr(s, i + length(k))
      sub(/^[ \t]*/, "", s)
      if (substr(s, 1, 1) != "\"") exit
      s = substr(s, 2)
      out = ""; esc = 0
      for (j = 1; j <= length(s); j++) {
        c = substr(s, j, 1)
        if (esc) { out = out (c == "n" ? "\n" : (c == "t" ? "\t" : c)); esc = 0; continue }   # JSON escapes: \n \t \" \\ \/
        if (c == "\\") { esc = 1; continue }
        if (c == "\"") break
        out = out c
      }
      print out; exit
    }' 2>/dev/null
}

tool="$(field .tool_name)"

# MGS_T_AWK: command text -> T (see the Bash branch). Needs only awk.
IFS= read -r -d '' MGS_T_AWK <<'MGS_T_EOF'
BEGIN { RS = "\001" }
{
  s = $0; n = length(s); out = ""; i = 1; atstart = 1
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == "\\") { out = out substr(s, i, 2); i += 2; atstart = 0; continue }
    if (c == "'") {
      e = index(substr(s, i + 1), "'")
      if (e == 0) { printf "%s", s; exit }
      out = out "_"; i += e + 1; atstart = 0; continue
    }
    if (c == "$" && substr(s, i + 1, 1) == "'") {
      j = i + 2
      while (j <= n) {
        d = substr(s, j, 1)
        if (d == "\\") { j += 2; continue }
        if (d == "'") break
        j++
      }
      if (j > n) { printf "%s", s; exit }
      out = out "_"; i = j + 1; atstart = 0; continue
    }
    if (c == "\"") {
      j = i + 1; dyn = 0
      while (j <= n) {
        d = substr(s, j, 1)
        if (d == "\\") { j += 2; continue }
        if (d == "\"") break
        if (d == "`" || (d == "$" && substr(s, j + 1, 1) == "(")) dyn = 1
        j++
      }
      if (j > n) { printf "%s", s; exit }
      if (dyn) out = out substr(s, i, j - i + 1)
      else out = out "_"
      i = j + 1; atstart = 0; continue
    }
    if (c == "#" && atstart) {
      e = index(substr(s, i), "\n")
      if (e == 0) i = n + 1; else i += e - 1
      continue
    }
    if (atstart && (c == ">" || c == "&" || c ~ /[0-9]/)) {
      rest = substr(s, i, 40)
      if (match(rest, /^(&>|[0-9]?>>?)[ \t]*\/dev\/null([ \t;|&)\n]|$)/) || match(rest, /^[0-9]?>&[0-9]([ \t;|&)\n]|$)/)) {
        l = RLENGTH; r = substr(rest, l, 1)
        if (r ~ /[ \t;|&)\n]/) l--
        i += l; out = out " "; continue
      }
    }
    out = out c
    atstart = (c == " " || c == "\t" || c == "\n" || c == ";" || c == "|" || c == "&" || c == "(")
    i++
  }
  printf "%s", out
}
MGS_T_EOF

# protected_entries TEXT: does the text name a protected store path? `.index` counts only as a path
# component (.index/x, ./.index, "=.index"), not as `.indexOf(` or `search.index.ts`.
protected_entries() {
  local re_idx='(^|[[:space:]/="'"'"'])\.index(/|[[:space:]"'"'"';)]|$)'
  case "$1" in
    *memory/entries*|*memory-public/entries*|*memory-graphs/*/entries*|*memory/eval/*) return 0 ;;
  esac
  [[ $1 =~ $re_idx ]]
}

# write_shape TEXT: does T look like a write (a redirect, a write verb, an interpreter or runner)?
write_shape() {
  case "$1" in
    *'>'*) return 0 ;;
    *'find '*'-delete'*) return 0 ;;
  esac
  # Keep in sync with RUNNERS in the search reader. Hooks also run standalone.
  local runners='sh|bash|zsh|dash|ksh|fish|csh|tcsh|eval|source|xargs|parallel|ssh|watch|su|docker|podman|kubectl|tmux|screen|script|at|batch|osascript|sandbox-exec|launchctl'
  # Keep the original write verbs as whole-word matches anywhere in T.
  local re_verb='(^|[[:space:];&|(`/\\])(tee|cp|mv|rm|unlink|shred|touch|truncate|dd|install|python[0-9.]*|node|bash|sh|zsh|eval|xargs|perl|ruby|awk|ln|rsync|patch)([[:space:]<>;|&)]|$)'
  [[ $1 =~ $re_verb ]] && return 0
  # Common words such as "at" and "script" are also tags and prose. Check
  # runner names only at a command boundary, skipping assignments and wrappers.
  local re_runner='(^|[[:space:];&|(`/\\])('"$runners"')([[:space:]<>;|&)]|$)'
  if [[ $1 =~ $re_runner ]]; then
    command -v awk >/dev/null 2>&1 || return 0
    if printf '%s\n' "$1" | awk -v runners="^($runners)$" '
      function runs(segment,    n, words, i, w, wrapper) {
        n = split(segment, words, " ")
        for (i = 1; i <= n; i++) {
          w = words[i]
          if (w ~ /^[A-Za-z_][A-Za-z0-9_]*=/) continue
          if (w ~ /^[0-9]*</) { if (w ~ /<$/) i++; continue }
          if (wrapper && w ~ /^-/) {
            # Only skip a second word for options that consume a value.
            if ((wrapper == "sudo" && w ~ /^(-u|-g|-C|--user|--group)$/) ||
                (wrapper == "env" && w ~ /^(-u|-C|--unset|--chdir)$/) ||
                (wrapper == "nice" && w == "-n") ||
                (wrapper ~ /^g?timeout$/ && w ~ /^(-k|-s|--kill-after|--signal)$/)) i++
            continue
          }
          if (wrapper ~ /^g?timeout$/) { wrapper = ""; continue }
          sub(/[<>].*/, "", w)
          sub(/^.*\//, "", w)
          sub(/^\\/, "", w)
          if (w ~ runners) return 1
          if (w ~ /^(if|then|elif|else|while|until|do|!|\{)$/) continue
          if (w !~ /^(sudo|env|nohup|timeout|gtimeout|nice|time|command|exec|builtin|setsid|caffeinate)$/) break
          wrapper = w
        }
        return 0
      }
      {
        count = split($0, segments, /[;&|()`]/)
        for (j = 1; j <= count; j++) if (runs(segments[j])) found = 1
      }
      END { exit !found }
    '; then return 0; fi
  fi
  [[ $1 =~ git[[:space:]]+(checkout|restore)[[:space:]] ]] && return 0
  # sed with an in-place flag anywhere among its options (-i, -ni, -E -i, --in-place)
  [[ $1 =~ sed[[:space:]]+([^[:space:];|&]+[[:space:]]+)*(-[A-Za-z]*i|--in-place) ]] && return 0
  return 1
}

deny() {
  cat <<JSON
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Never write memory entries or .index/ by hand — a manual file skips index sync, dedup, the near-dup guard, and auto-commit (see MEMORY-GUARDRAILS.md). This covers memory/ and EVERY memory-graphs/<name>/ store. Capture/update via the CLI instead:\n  npx tsx src/cli.ts add --title … --type … [--people …] [--source-ids …] --body \"…\"\n  (same --source-ids updates in place; manual notes: add --update <id>; membership: copy|move <id> --to <graph>)\nEach store's summaries/ Synthesis, plus memory/connectors/, memory/routing/, and memory/graphs/ stay editable."}}
JSON
  exit 0
}

deny_queue() {
  cat <<JSON
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Never hand-edit the review queue — its rows carry content hashes that must match the store, and a hand-written row is either ignored or acted on against the wrong text. Use the CLI:\n  npx tsx src/cli.ts queue add <id> --to <graph> --reason \"…\" [--summary-file <path>]\n  npx tsx src/cli.ts queue approve|dismiss <id> --graph <graph>\n  npx tsx src/cli.ts queue list [--graph <graph>] [--json]"}}
JSON
  exit 0
}

case "$tool" in
  Write|Edit|NotebookEdit)
    file_path="$(field .tool_input.file_path)"
    [ -n "$file_path" ] || file_path="$(field .tool_input.notebook_path)"
    # Extraction failed outright → match the raw payload rather than allowing.
    [ -n "$file_path" ] || file_path="$input"
    case "$file_path" in
      *memory/entries/*|*memory-public/entries/*|*memory-graphs/*/entries/*|*.index/*|*memory/eval/*) deny ;;
      *memory/graphs/queue.json*) deny_queue ;;
    esac
    ;;
  Bash)
    cmd="$(field .tool_input.command)"
    [ -n "$cmd" ] || cmd="$input"
    # Only deny commands that reference the protected paths AND look like a
    # write (redirect/copy/move/delete/in-place edit/interpreter). Plain reads
    # pass, and `cli.ts add` never mentions memory/entries at all.
    # The protected-path test looks at the FULL text (heredoc bodies and quoted
    # strings included). The write-shape test looks at T: the command with
    # harmless redirects (2>/dev/null, 2>&1 ...), single-quoted strings, comments
    # and double-quoted strings without $( or a backtick blanked, so a `>` or a
    # verb inside a grep pattern or a --body text is not a write. An unterminated
    # quote makes T the full text (fail closed).
    t="$(printf '%s' "$cmd" | awk "$MGS_T_AWK" 2>/dev/null)"
    [ -n "$t" ] || t="$cmd"
    # also look at the text with quotes and doubled slashes removed: memory/"entries"/a.md
    pcmd="$cmd"$'\n'"$(printf '%s' "$cmd" | sed "s/[\"'\\\\]//g; s#/\./#/#g; s#//*#/#g")"
    if protected_entries "$pcmd" && write_shape "$t"; then deny; fi
    case "$pcmd" in
      *memory/graphs/queue.json*)
        if write_shape "$t"; then deny_queue; fi
        ;;
    esac
    ;;
esac

# Anything else passes: emit nothing, exit 0.
exit 0
