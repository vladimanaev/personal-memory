#!/usr/bin/env bash
# Codex PreToolUse guard for the personal-memory repo.
#
# Memory entries must be created, updated, or deleted through the memory CLI so
# index sync, dedup, near-duplicate detection, and nested git checkpointing run.
# This is additive Codex support; the existing Claude Code hooks remain intact.

# NOTE: deliberately no `set -e`. A hook that exits non-zero is a NON-BLOCKING
# error — the harness logs it and runs the tool anyway — so an internal failure
# must never abort this script before it reaches a decision. That is also why
# field extraction does not depend on `node` alone: in a minimal image the guard
# would otherwise silently ALLOW every write.
set -uo pipefail

input="$(cat)"

# Leaf-key scan: finds "key":"value" anywhere in the payload.
raw_field() {
  printf '%s' "$input" | awk -v key="$1" '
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

json_get() {
  local out p
  if command -v node >/dev/null 2>&1; then
    # Use stdin for payloads larger than the argument limit. Let Node drain
    # stdout on normal exit so the guard sees the entire selected field.
    out="$(printf '%s' "$input" | node -e '
const data = JSON.parse(require("fs").readFileSync(0, "utf8") || "{}");
const paths = process.argv.slice(1);
for (const path of paths) {
  let cur = data;
  for (const key of path.split(".")) cur = cur == null ? undefined : cur[key];
  if (typeof cur === "string") {
    process.stdout.write(cur);
    break;
  }
}
' "$@" 2>/dev/null)"
    [ -n "$out" ] && { printf '%s' "$out"; return; }
  fi
  for p in "$@"; do
    out="$(raw_field "${p##*.}")"
    [ -n "$out" ] && { printf '%s' "$out"; return; }
  done
}

tool="$(json_get tool_name toolName name || true)"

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
tool_input="$(json_get tool_input input arguments || true)"
file_path="$(json_get tool_input.file_path tool_input.notebook_path tool_input.path file_path path || true)"
command="$(json_get tool_input.command tool_input.cmd command cmd || true)"
# Extraction failed outright → match the raw payload rather than allowing.
[ -n "$file_path" ] || file_path="$input"
[ -n "$command" ] || command="$input"

deny() {
  cat <<'JSON'
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Never write memory entries or .index/ by hand — covers BOTH stores (memory/ and memory-public/). Capture/update via the CLI instead:\n  npx tsx src/cli.ts add --title ... --type ... [--graph public|private] [--people ...] [--source-ids ...] --body \"...\"\nDelete via:\n  npx tsx src/cli.ts remove <id>\nReclassify via:\n  npx tsx src/cli.ts move <id> --to <graph>\nmemory/summaries/ Synthesis, memory/connectors/, and memory/routing/ overrides remain editable."}}
JSON
  exit 0
}

is_protected_path() {
  case "$1" in
    *memory/entries/*|memory/entries/*|./memory/entries/*) return 0 ;;
    *memory-public/entries/*|memory-public/entries/*|./memory-public/entries/*) return 0 ;;
    *memory-graphs/*/entries/*|memory-graphs/*/entries/*|./memory-graphs/*/entries/*) return 0 ;;
    *.index/*|.index/*|./.index/*) return 0 ;;
    # the review queue: rows carry content hashes that must match the store
    *memory/graphs/queue.json|memory/graphs/queue.json|./memory/graphs/queue.json) return 0 ;;
    *) return 1 ;;
  esac
}

case "$tool" in
  Write|Edit|NotebookEdit)
    if is_protected_path "$file_path"; then
      deny
    fi
    ;;
  apply_patch|Edit|Write)
    while IFS= read -r line; do
      case "$line" in
        "*** Add File: "*|"*** Update File: "*|"*** Delete File: "*)
          path="${line#*** Add File: }"
          path="${path#*** Update File: }"
          path="${path#*** Delete File: }"
          if is_protected_path "$path"; then
            deny
          fi
          ;;
      esac
    done <<<"$tool_input"
    ;;
  Bash)
    # No early exit for `cli.ts add` / `cli.ts remove`: `cli.ts add x; rm memory/entries/a`
    # must still deny. The CLI's own quoted arguments are blanked in T below.
    # The protected-path test looks at the FULL text; the write-shape test looks at
    # T: harmless redirects (2>/dev/null, 2>&1 ...), single-quoted strings, comments
    # and double-quoted strings without $( or a backtick blanked. An unterminated
    # quote makes T the full text (fail closed).
    t="$(printf '%s' "$command" | awk "$MGS_T_AWK" 2>/dev/null)"
    [ -n "$t" ] || t="$command"
    # also look at the text with quotes and doubled slashes removed: memory/"entries"/a.md
    pcmd="$command"$'\n'"$(printf '%s' "$command" | sed "s/[\"'\\\\]//g; s#/\./#/#g; s#//*#/#g")"
    if { protected_entries "$pcmd" || [[ $pcmd == *memory/graphs/queue.json* ]]; } && write_shape "$t"; then deny; fi
    ;;
esac

exit 0
