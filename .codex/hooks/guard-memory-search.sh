#!/usr/bin/env bash
# Codex PreToolUse guard for memory-store discovery.
#
# Recall must go through the hybrid memory CLI, not ad hoc file search: keyword
# search misses semantic matches, returns no ranking, and hands back raw files
# stripped of the `⤷ superseded by` / `status: resolved by` chain annotations —
# so a settled matter reads as still open.
#
# Denies three shapes:
#   1. a search/bulk read that NAMES a store (memory/, memory-graphs/, .index/),
#   2. an UNSCOPED recursive sweep that never names it but walks into it anyway
#      (`grep -rli "jane doe" .`, `rg jane`, `find . -name …`) — the form
#      hand-search actually takes in practice,
#   3. rg run with --no-ignore outside an allow-listed code directory.
#
# Kept behaviourally in sync with .claude/hooks/guard-memory-search.sh.
#
# NOTE: deliberately no `set -e`. A hook that exits non-zero is a NON-BLOCKING
# error — the harness logs it and runs the tool anyway — so an internal failure
# must fall through to an explicit decision, never abort the script. For the
# same reason field extraction never depends on a single binary being present.

set -uo pipefail

input="$(cat)"

# Leaf-key scan: finds "key":"value" anywhere in the payload, so it works for
# both tool_input.command and a top-level command.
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

# node first (repo baseline, handles nesting/escapes properly), awk as fallback
# so a minimal image cannot turn the guard into a silent allow.
field() {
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

# A heredoc body is stdin DATA when its command only stores or reads it as data,
# and matching it then denies harmless commands whose text merely MENTIONS a store
# (`tool.py msg x <<'EOF' … cat memory/a.md … EOF`). But a body can equally be CODE
# or a PATH LIST (`bash <<EOF`, `xargs cat <<EOF`, `… | python3`), and a scanner
# cannot tell the two apart across every shell construct. So the body is stripped
# ONLY when the ENTIRE command is exactly one of these shapes; anything else is
# matched whole (no stripping). T is a plain token [A-Za-z0-9_./~@%+=:,-]+ (or a
# single-quoted string); WORD is [A-Za-z_][A-Za-z0-9_]*; one heredoc, nothing after
# the terminator but empty lines. The first line that equals WORD must be the last
# line, and a body line that merely STARTS with WORD voids the shape.
#   A  python|python3 <path>.py T* <<'WORD' | <<"WORD"   ... WORD   (QUOTED: an unquoted
#      body is expanded by the shell, so $(…) in it would run)
#   B  git commit T* -F - T* <<'WORD'  ... WORD                    (message on stdin)
#      gh pr|issue create|edit T* --body-file - T* <<'WORD' ... WORD   (-F for --body-file)
#   C  cat > <file> <<'WORD'  ... WORD                             (or >>; not /dev/*, not -)
# B is the message-on-stdin form: a quoted heredoc at the top level, so the shell
# never parses the body. The `-m "$(cat <<'WORD' … )"` form is NOT a shape: bash 3.2
# and /bin/sh (macOS defaults; Codex runs bash -lc) look for the closing `)` inside
# the body, so a body line like `)" ; cmd ; : "` ends the substitution and runs `cmd`.
# A and C take a PLAIN path (see relok): that is what keeps a script that EXECUTES
# its stdin (python's own code.py, pdb.py) and a file that runs on its own later
# (~/.zshenv, .git/hooks/*) out of the whitelist. The path is also RESOLVED (symlinks
# followed, see mgs_resolve) and the resolved path must pass the same checks, so a
# symlink inside the repo cannot point outside it, into a hidden or vendored
# directory, or into a store. A C target that already exists with more than one hard
# link is refused too (same inode as some other file).
#   - A repo-relative A script or C target counts only when the payload cwd IS the
#     repo top level (hd_root, else the repo holding this hook): `python3 code.py`
#     run from another directory is some other file. No cwd in the payload, no strip.
#   - An ABSOLUTE A script counts only when it equals, character for character, an
#     entry of MEMORY_GUARD_STDIN_SCRIPTS (colon-separated; a leading ~/ means
#     $HOME, on the entries and on the command). The hook reads it from ITS OWN
#     environment, set in user-level settings; a command cannot change it. Every
#     listed script must read stdin as data: that is a property the guard assumes.
#   - C also takes /tmp/, /private/tmp/ and /var/folders/ targets (cwd-independent).
#   - `..` is rejected everywhere. C needs a data file (.md .txt .csv .log).
# The command line stays matched as before.

# mgs_resolve <path> <cwd>: the physical path (every symlink followed, in the
# directories and in the last component, dangling links included), or nothing and
# status 1. A relative path is taken from <cwd>. Components that do not exist yet
# (a file about to be created) are kept as written: the command fails on them, and
# the callers check them lexically. A dangling link in a directory position fails.
mgs_resolve() {
  local p="$1" d b t n=0 rest
  case "$p" in
    /*) ;;
    *) [ -n "$2" ] || return 1; p="$2/$p" ;;
  esac
  while [ "$n" -lt 40 ]; do
    d="${p%/*}"; b="${p##*/}"; rest=""
    while [ -n "$d" ] && [ ! -d "$d" ]; do
      [ -L "$d" ] && return 1
      rest="/${d##*/}$rest"
      d="${d%/*}"
    done
    [ -n "$d" ] || d=/
    d="$(cd -P -- "$d" 2>/dev/null && pwd -P)" || return 1
    if [ -z "$rest" ] && [ -L "$d/$b" ]; then
      t="$(readlink -- "$d/$b")" || return 1
      case "$t" in
        /*) p="$t" ;;
        *) p="$d/$t" ;;
      esac
      n=$((n + 1))
      continue
    fi
    printf '%s\n' "${d%/}$rest/$b"
    return 0
  done
  return 1
}

strip_heredoc_bodies() {
  local root cwdc rel=0 text t1 t2 t3 ra="" rc="" alink=0 e
  root="${hd_root:-}"
  [ -n "$root" ] || root="$(dirname "${BASH_SOURCE[0]}")/../.."
  root="$(cd -P -- "$root" 2>/dev/null && pwd -P)"
  cwdc=""
  [ -n "${hd_cwd:-}" ] && cwdc="$(cd -P -- "$hd_cwd" 2>/dev/null && pwd -P)"
  [ -n "$root" ] && [ "$root" = "$cwdc" ] && rel=1
  # Resolve the A script (2nd word) and the C target (3rd word) of the first line
  # BEFORE awk judges them. Plain path characters only: anything else is left to
  # awk, which rejects it without looking at the resolved value.
  text="$(cat)"
  # read -r stops at the first newline. Trimming the suffix with %% first
  # makes Bash try the pattern at every position on long single lines.
  read -r t1 t2 t3 _ <<<"$text"
  case "$t1" in
    python|python3) e="$t2" ;;
    cat) e="$t3" ;;
    *) e="" ;;
  esac
  case "$e" in
    "") ;;
    *[!A-Za-z0-9_@%+,:./~-]*) ;;
    *)
      case "$e" in
        "~/"*) [ -n "${HOME:-}" ] && e="$HOME${e#"~"}" ;;
      esac
      case "$e" in
        "~"*) ;;
        *)
          if [ "$t1" = cat ]; then
            rc="$(mgs_resolve "$e" "$cwdc")"
            # A hard link looks like a harmless path but is the same inode as some
            # other file (`ln ~/.zshenv notes.md`): an existing regular file with
            # more than one link is not a plain data file. (find -links is POSIX;
            # stat flags differ between BSD and GNU.)
            if [ -n "$rc" ] && [ -f "$rc" ] && [ -n "$(find "$rc" -type f -links +1 -print 2>/dev/null)" ]; then
              rc=""
            fi
          else
            ra="$(mgs_resolve "$e" "$cwdc")"
            [ -L "$e" ] && alink=1
          fi
          ;;
      esac
      ;;
  esac
  # LC_ALL=C: bracket ranges are plain ASCII, so no locale can widen a path class.
  # The settings go in through the environment, not -v, so awk never unescapes them.
  printf '%s\n' "$text" | LC_ALL=C MGS_LIST="${MEMORY_GUARD_STDIN_SCRIPTS:-}" MGS_HOME="${HOME:-}" MGS_REL="$rel" \
    MGS_ROOT="$root" MGS_RA="$ra" MGS_RC="$rc" MGS_ALINK="$alink" awk -v sqc="'" '
    # Repo-relative path, or 0. Plain characters only (the callers match
    # [A-Za-z0-9_@%+,:./-]: no $ = \ quotes globs braces or non-ASCII), and no
    # absolute path, `~`, `..` segment, empty segment, hidden segment (.git,
    # .claude, .venv, .envrc …) or vendored-code directory. Lexical only: the
    # RESOLVED path gets the same test (see inrepo), which is what follows symlinks.
    function relok(p,   n, s, i, c) {
      c = substr(p, 1, 1)
      if (c == "/" || c == "-" || index(p, "~")) return 0
      n = split(p, s, "/")
      for (i = 1; i <= n; i++) {
        if (s[i] == "") return 0
        if (s[i] != "." && substr(s[i], 1, 1) == ".") return 0
        if (s[i] == "site-packages" || s[i] == "dist-packages" || s[i] == "node_modules") return 0
      }
      return 1
    }
    # A RESOLVED path (symlinks followed) that lies inside the repo, passes relok,
    # and is not inside a store.
    function inrepo(rp,   pre, r, n, s, i) {
      pre = root "/"
      if (rp == "" || root == "" || substr(rp, 1, length(pre)) != pre) return 0
      r = substr(rp, length(pre) + 1)
      if (!relok(r)) return 0
      n = split(r, s, "/")
      for (i = 1; i <= n; i++) {
        if (s[i] == "memory" || s[i] == "memory-public" || s[i] == "memory-graphs") return 0
      }
      return 1
    }
    # A RESOLVED path under one of the temp dirs, and plain below it.
    function intmp(rp,   i) {
      for (i = 1; i <= nt; i++) {
        if (substr(rp, 1, length(tmp[i])) == tmp[i]) return relok(substr(rp, length(tmp[i]) + 1))
      }
      return 0
    }
    function dd(p,   n, s, i) {
      n = split(p, s, "/")
      for (i = 1; i <= n; i++) if (s[i] == "..") return 1
      return 0
    }
    function expand(p) {
      if (home != "" && substr(p, 1, 2) == "~/") return home substr(p, 2)
      return p
    }
    # Shape A script: an exact entry of the allowlist (itself not a symlink), or a
    # plain repo-relative path that also RESOLVES to a .py file inside the repo.
    function astok(t,   e) {
      if (dd(t)) return 0
      e = expand(t)
      if (substr(e, 1, 1) == "/") return ((e in allow) && !alink)
      return (rel && relok(t) && inrepo(resa) && resa ~ /\.py$/)
    }
    # Shape C target: a data file either way; a plain repo-relative path (cwd = repo)
    # or a plain path under a temp dir, and the RESOLVED path must be in the same
    # place (inside the repo, or under a temp dir) and still a data file.
    function ctok(t,   i) {
      if (t !~ /[A-Za-z0-9_]\.(md|txt|csv|log)$/) return 0
      if (resc !~ /[A-Za-z0-9_]\.(md|txt|csv|log)$/) return 0
      for (i = 1; i <= nt; i++) {
        if (substr(t, 1, length(tmp[i])) == tmp[i]) return (relok(substr(t, length(tmp[i]) + 1)) && intmp(resc))
      }
      return (rel && relok(t) && inrepo(resc))
    }
    BEGIN {
      home = ENVIRON["MGS_HOME"]; rel = (ENVIRON["MGS_REL"] == "1")
      root = ENVIRON["MGS_ROOT"]; resa = ENVIRON["MGS_RA"]; resc = ENVIRON["MGS_RC"]
      alink = (ENVIRON["MGS_ALINK"] == "1")
      nt = split("/tmp/ /private/tmp/ /var/folders/ /private/var/folders/", tmp, " ")
      m = split(ENVIRON["MGS_LIST"], ent, ":")
      for (i = 1; i <= m; i++) {
        e = expand(ent[i])
        if (e ~ /^\/[A-Za-z0-9_@%+,.\/-]+\.py$/ && !dd(e) && e !~ /\/\//) allow[e] = 1
      }
      T = "([A-Za-z0-9_./~@%+=:,-]+|" sqc "[^" sqc "]*" sqc ")"
      W = "[A-Za-z_][A-Za-z0-9_]*"
      P = "[A-Za-z0-9_@%+,:./-]+"
      PA = "[A-Za-z0-9_@%+,:./~-]+"
      hq = " <<(" sqc W sqc "|\"" W "\")$"
      ra = "^python3? " PA "\\.py( " T ")*" hq
      rb = "^git commit( " T ")* -F -( " T ")*" hq
      rg = "^gh (pr|issue) (create|edit)( " T ")* (--body-file|-F) -( " T ")*" hq
      rcat = "^cat >>? " P " <<" sqc W sqc "$"
      rq = "<<[\"" sqc "]?" W "[\"" sqc "]?$"
      qs = "[\"" sqc "]"
    }
    { L[NR] = $0 }
    END {
      n = NR
      while (n > 0 && L[n] == "") n--
      ok = 0
      if (n >= 2) {
        h = L[1]
        isa = (h ~ ra); isb = (h ~ rb || h ~ rg); isc = (h ~ rcat)
        if (isa) { split(h, hp, " "); if (!astok(hp[2])) isa = 0 }
        if (isc) { split(h, hp, " "); if (!ctok(hp[3])) isc = 0 }
        if (isa || isb || isc) {
          match(h, rq)
          w = substr(h, RSTART + 2); gsub(qs, "", w)
          k = 2; bad = 0
          while (k <= n && L[k] != w) {
            if (substr(L[k], 1, length(w)) == w) bad = 1
            k++
          }
          if (k == n && n >= 2 && !bad) ok = 1
        }
      }
      for (k = 1; k <= NR; k++) {
        if (!ok || k == 1) print L[k]
      }
    }
  '
}

cmd="$(field tool_input.command tool_input.cmd command cmd)"
if [ -n "$cmd" ]; then
  # Match the command LINES only; heredoc bodies are data (see above). If
  # stripping yields nothing (no awk), keep the full text.
  # The command runs in tool_input.workdir when the payload has one (the exec
  # shape), else in cwd. A relative workdir is resolved against cwd; with no cwd
  # to resolve it, hd_cwd stays empty and nothing is stripped.
  hd_cwd="$(field cwd)"
  hd_wd="$(field tool_input.workdir workdir)"
  if [ -n "$hd_wd" ]; then
    case "$hd_wd" in
      /*) hd_cwd="$hd_wd" ;;
      *) if [ -n "$hd_cwd" ]; then hd_cwd="$hd_cwd/$hd_wd"; fi ;;
    esac
  fi
  hd_root=""
  stripped="$(printf '%s\n' "$cmd" | strip_heredoc_bodies)"
  [ -n "$stripped" ] && cmd="$stripped"
else
  # Extraction failed outright → match the raw payload rather than waving it through.
  cmd="$input"
fi

deny() {
  cat <<'JSON'
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Don't hand-search the memory store — it misses semantic matches, returns no ranking, and hides superseded/resolved chain status (a settled matter reads as still open). Recall via the CLI instead:\n  npx tsx src/cli.ts recall \"<question form>\" \"<keyword form>\" \"<entity form>\" [--person X] [--type Y] [--since DATE] [--format json]\n  npx tsx src/cli.ts person <slug>   |   npx tsx src/cli.ts list [filters]\nAdd --complete when the answer must be exhaustive. Then read only the specific files that result cites, and follow any \"superseded by\" pointer before answering.\n(A commit or PR message that only MENTIONS a store: pass it on stdin with git commit -F - <<'EOF' ... EOF or gh pr create --body-file - <<'EOF' ... EOF; the -m \"$(cat <<EOF ...)\" form is always matched whole.)"}}
JSON
  exit 0
}

deny_sweep() {
  cat <<'JSON'
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"That's an unscoped recursive search of the current tree — it walks straight into the memory store even though it never names it, which is exactly how hand-search happens in practice. It misses semantic matches, returns no ranking, and hides superseded/resolved chain status.\nLooking for MEMORIES? Use the CLI:\n  npx tsx src/cli.ts recall \"<question form>\" \"<keyword form>\" \"<entity form>\" [--person X] [--type Y] [--since DATE]\n  npx tsx src/cli.ts person <slug>   |   npx tsx src/cli.ts list [filters]\nLooking for CODE? This rule matched a recursive grep/rg/find whose path is \".\" or has no \"/\". Give an explicit path with a \"/\" (src/, skills/, scripts/, ~/.claude/workflows) and the same command passes; do not retry it unchanged."}}
JSON
  exit 0
}

# The memory CLI passes untouched, but only when the WHOLE command is the CLI:
# `[cd PATH && ] [VAR=x] [npx] tsx src/cli.ts ARGS`, harmless redirects (2>/dev/null,
# 2>&1 ...), and pipes into read-only filters (grep/head/tail/sed -n/cat/wc/sort/uniq,
# none with a file argument). No ; || & newline # < > ( ) { } backtick or $( outside
# single quotes. Anything else (`cat memory/entries/a.md # cli.ts`, a recall chained
# with a sweep) is checked like any other command.
IFS= read -r -d '' MGS_CLI_AWK <<'MGS_CLI_EOF'
BEGIN { RS = "\001"; nt = 0; bad = 0 }
function no() { print "NO"; exit }
function addtok(t, isop) { nt++; tok[nt] = t; op[nt] = isop; gl[nt] = wglob; wglob = 0 }
{
  s = $0; n = length(s); i = 1; w = ""; inw = 0; wglob = 0
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == " " || c == "\t") { if (inw) { addtok(w, 0); w = ""; inw = 0 } i++; continue }
    if (!inw) {
      rest = ""
      if (c == ">" || c == "&" || c ~ /[0-9]/) {
        rest = substr(s, i, 40)
        if (match(rest, /^(&>|[0-9]?>>?)[ \t]*\/dev\/null([ \t|]|$)/)) {
          l = RLENGTH; if (substr(rest, l, 1) == " " || substr(rest, l, 1) == "\t" || substr(rest, l, 1) == "|") l--
          i += l; continue
        }
        if (match(rest, /^[0-9]?>&[0-9]([ \t|]|$)/)) {
          l = RLENGTH; if (substr(rest, l, 1) == " " || substr(rest, l, 1) == "\t" || substr(rest, l, 1) == "|") l--
          i += l; continue
        }
      }
    }
    if (c == "'") {
      e = index(substr(s, i + 1), "'"); if (e == 0) no()
      w = w substr(s, i, e + 1); inw = 1; i += e + 1; continue
    }
    if (c == "\"") {
      j = i + 1
      while (j <= n) {
        d = substr(s, j, 1)
        if (d == "\\") { if (substr(s, j + 1, 1) == "$") no(); j += 2; continue }
        if (d == "\"") break
        if (d == "`" || (d == "$" && (substr(s, j + 1, 1) == "(" || substr(s, j + 1, 1) == "["))) no()
        j++
      }
      if (j > n) no()
      w = w substr(s, i, j - i + 1); inw = 1; i = j + 1; continue
    }
    if (c == "\\") { w = w substr(s, i, 2); inw = 1; i += 2; continue }
    if (c == "`" || c == "\n" || c == ";" || c == "#" || c == "(" || c == ")" || c == "{" || c == "}" || c == "<" || c == ">") no()
    if (c == "$" && (substr(s, i + 1, 1) == "(" || substr(s, i + 1, 1) == "'" || substr(s, i + 1, 1) == "[")) no()
    if (c == "*" || c == "?" || c == "[") wglob = 1
    if (c == "&") {
      if (substr(s, i + 1, 1) == "&" && !inw) { addtok("&&", 1); i += 2; continue }
      if (substr(s, i + 1, 1) == "&" && inw) { addtok(w, 0); w = ""; inw = 0; addtok("&&", 1); i += 2; continue }
      no()
    }
    if (c == "|") {
      if (substr(s, i + 1, 1) == "|" || substr(s, i + 1, 1) == "&") no()
      if (inw) { addtok(w, 0); w = ""; inw = 0 }
      addtok("|", 1); i++; continue
    }
    w = w c; inw = 1; i++
  }
  if (inw) addtok(w, 0)
  # first stage: [cd PATH &&] [VAR=val ...] (npx tsx | tsx) [./]src/cli.ts ARGS
  k = 1; cdp = ""
  if (nt >= 3 && tok[1] == "cd" && !op[2] && op[3] && tok[3] == "&&") { cdp = tok[2]; k = 4 }
  if (cdp != "") {
    if (cdp ~ /[$\\`*?\[]/) no()
    if (cdp ~ /^'.*'$/ || cdp ~ /^".*"$/) cdp = substr(cdp, 2, length(cdp) - 2)
    if (cdp ~ /['"]/) no()
  }
  while (k <= nt && !op[k] && tok[k] ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
    if (tok[k] !~ /^(MEMORY_[A-Z0-9_]*|NO_COLOR|TZ|LANG|LC_[A-Z_]+)=/) no()
    if (tok[k] ~ /\$/) no()
    k++
  }
  if (k <= nt && tok[k] == "npx") k++
  if (k > nt || tok[k] != "tsx") no()
  k++
  if (k > nt || (tok[k] != "src/cli.ts" && tok[k] != "./src/cli.ts")) no()
  k++
  while (k <= nt && tok[k] != "|") { if (op[k]) no(); k++ }
  # filter stages
  while (k <= nt) {
    k++                                     # past the pipe
    if (k > nt || op[k]) no()
    v = tok[k]; k++
    npos = 0; havepat = 0; hasn = 0; script = ""
    while (k <= nt && tok[k] != "|") {
      if (op[k]) no()
      if (gl[k]) no()
      a = tok[k]
      if (v == "grep") {
        if (a ~ /^--(color(=[a-z]+)?|line-buffered|no-messages)$/) { k++; continue }
        if (a ~ /^--/) no()
        if (a == "-e" || a == "-A" || a == "-B" || a == "-C" || a == "-m") { if (a == "-e") havepat = 1; k += 2; if (k - 1 > nt) no(); if (gl[k - 1]) no(); continue }
        if (a ~ /^-[0-9]+$/) { k++; continue }
        if (a ~ /^-[A-Za-z]+$/) { if (a ~ /[eABCmfrRdD]/) no(); k++; continue }
        npos++; k++; continue
      } else if (v == "head" || v == "tail") {
        if (a == "-n" || a == "-c") { k += 2; if (k - 1 > nt) no(); continue }
        if (a ~ /^-[0-9]+$/ || a ~ /^-[nc][0-9]+$/) { k++; continue }
        no()
      } else if (v == "cat" || v == "wc") {
        if (a ~ /^-[A-Za-z]+$/) { k++; continue }
        no()
      } else if (v == "sort") {
        if (a ~ /^-[rnufbdhV]+$/) { k++; continue }
        no()
      } else if (v == "uniq") {
        if (a ~ /^-[cduiz]+$/) { k++; continue }
        no()
      } else if (v == "sed") {
        if (a == "-n") { hasn = 1; k++; continue }
        npos++; script = a; k++; continue
      } else no()
    }
    if (v == "grep") { if (havepat ? npos != 0 : npos != 1) no() }
    else if (v == "sed") { if (!hasn || npos != 1 || script !~ /^'?[0-9$]+(,[0-9$]+)?p'?$/) no() }
  }
  if (cdp != "") print "OKCD " cdp
  else print "OK"
}
MGS_CLI_EOF

mgs_cli_only() {
  local out root cdp
  out="$(printf '%s' "$1" | awk "$MGS_CLI_AWK" 2>/dev/null)"
  case "$out" in
    OK) return 0 ;;
    "OKCD "*)
      # `cd PATH &&` counts only when PATH is this repo's root
      cdp="${out#OKCD }"
      case "$cdp" in
        "~"|"~/"*) cdp="${HOME:-}${cdp#"~"}" ;;
      esac
      root="${CLAUDE_PROJECT_DIR:-}"
      [ -n "$root" ] || root="$(dirname "${BASH_SOURCE[0]}")/../.."
      root="$(cd -P -- "$root" 2>/dev/null && pwd -P)"
      [ -n "$root" ] && [ "$(cd -P -- "$cdp" 2>/dev/null && pwd -P)" = "$root" ] && return 0
      ;;
  esac
  return 1
}

# Sanctioned retrieval: any memory-CLI invocation passes untouched. (Previously
# this listed query/person/list and omitted `recall`, the documented primary.)
case "$cmd" in
  *cli.ts*) if mgs_cli_only "$cmd"; then exit 0; fi ;;
esac

# Stage 1 — is there a filesystem search / bulk-read verb at all? Plain git
# inspection (`git -C memory log|status|diff`) carries none; `git grep` does.
case "$cmd" in
  *grep*|*rg\ *|*fd\ *|*ag\ *|*ack*|*find\ *|*cat\ *|*head\ *|*tail\ *|*less\ *|*more\ *|*ls\ *|*awk*|*sed\ *|*wc\ *|*sort\ *|*xargs*|*tree*) ;;
  *) exit 0 ;;
esac

# Stage 2a — does it name a store outright? "/memory/" (with slashes) rather
# than a bare "memory/", so "personal-memory/src" does not match.
case " $cmd " in
  *memory/entries*|*memory/summaries*|*memory-graphs/*|*memory-public/*|*/memory/*|*\ memory/*|*.index/*) deny ;;
esac
# A bare store path can end at a shell operator or a line break.
re_store="(^|[[:space:];&|()<>\`])(\\./)?memory([[:space:];&|()<>\`]|$)"
if [[ $cmd =~ $re_store ]]; then deny; fi

# Only the segment BEFORE the first pipe reads the filesystem; anything after one
# filters stdin (`git log | grep foo`). This must not be a blunt "contains a pipe
# → allow": `grep -rli jane . | head` walks the tree and pipes the result onward.
# The cut is at the first UNQUOTED pipe: a pipe inside a quoted pattern
# (`grep -rE 'a|b' ~/code/x`) is regex alternation, and cutting there would
# drop the path arguments and misread a scoped search as an unscoped sweep.
# Omit input and output redirects from the scan. A redirect
# destination is not a search target, even if it contains "/" or names src.
# Print intact spans so macOS awk never copies a growing prefix in a loop.
walk="$(printf '%s' "$cmd" | awk '
  BEGIN { RS = "\001" }
  !index($0, "|") && !index($0, ">") && !index($0, "<") { printf "%s", $0; next }
  { s = $0; q = ""; n = length(s); start = 1; redirect = 0
    for (i = 1; i <= n; i++) {
      c = substr(s, i, 1)
      if (q == "") {
        if (redirect && c ~ /[ \t\n;&|()<>]/) {
          start = i; redirect = 0
        }
        if (c == "|") break
        # Keep << and <<< with their operands for the existing heredoc rules.
        if (c == "<" && substr(s, i + 1, 1) == "<") {
          while (substr(s, i + 1, 1) == "<") i++
          continue
        }
        if (c == "<" || c == ">" || (c == "&" && substr(s, i + 1, 1) == ">")) {
          printf "%s ", substr(s, start, i - start)
          if (c == "&") i++
          if (substr(s, i + 1, 1) ~ /[>&|]/) i++
          while (substr(s, i + 1, 1) ~ /[ \t]/) i++
          redirect = 1
          continue
        }
        if (c == "\\") i++
        else if (c == "\047" || c == "\"") q = c
      }
      else if (c == q) q = ""
      else if (q == "\"" && c == "\\") i++
    }
    if (!redirect) printf "%s", substr(s, start, i - start) }')"

# Stage 2b — recursive sweep, or rg with the ignore rules disabled (which would
# reach into the gitignored stores even from a scoped path).
#
# Is it recursive? rg/ag/ack/fd/find always are. grep (any *grep* verb: ggrep,
# ugrep, `git grep`…) only with a WHOLE option token — a short cluster that holds
# r/R, --rec… / --der… (abbreviations of --recursive / --dereference-recursive)
# or `-d recurse` — never with an "r" that merely sits in a path or pattern
# (`grep -o x ~/.cache/some-board/f.md`). ls only with a whole -…R… /
# --recursive token. Plain [[ =~ ]] over the walk text: linear in its size. A
# quoted pattern holding " -r " is a false deny, which fails closed.
sweeper=0
# Recursion flags are matched on the walk text with quotes and backslashes
# removed: `grep -''r`, `-\r`, `-"r"` all reach the shell as `-r`. Removing
# characters only adds denies (fail closed). `ag` counts only as a command word
# (not the tail of `git tag `).
wr="$(printf '%s' "$walk" | sed "s/[\"'\\\\]//g")"
re_ag="(^|[[:space:];&(\`/])ag[[:space:]]"
case "$walk" in
  *rg\ *|*fd\ *|*ack\ *|*find\ *) sweeper=1 ;;
esac
if [[ $wr =~ $re_ag ]]; then sweeper=1; fi
ws='[[:space:]]'
flag_end='([[:space:];)&|`]|$)'
case "$walk" in
  *grep*)
    q="[\"']?"
    re_short="(^|$ws)$q-[A-Za-z0-9]*[rR]"
    re_long="(^|$ws)$q--(rec|der)[a-z-]*(=|$flag_end)"
    re_dir="(^|$ws)$q(-d$ws*|--d[a-z]*=|--d[a-z]*$ws+)${q}recurse$flag_end"
    if [[ $wr =~ $re_short ]] || [[ $wr =~ $re_long ]] || [[ $wr =~ $re_dir ]]; then sweeper=1; fi ;;
esac
case "$walk" in
  *ls\ *)
    re_ls="ls$ws+([^;&|]*$ws)?(-[A-Za-z]*R[A-Za-z]*|--recursive)$flag_end"
    if [[ $wr =~ $re_ls ]]; then sweeper=1; fi ;;
esac
case "$walk" in
  *rg*--no-ignore*|*rg*\ -uuu*|*rg*\ -uu*|*rg*\ -u*) sweeper=1 ;;
esac
[ "$sweeper" = 1 ] || exit 0

# Scoped to somewhere concrete? A bare "." target, or no path at all, means
# "sweep the current tree" — everything else names a real path.
swept=0
case "$walk" in
  *\ .|*\ .\ *|*\ ./*) swept=1 ;;
esac
case "$walk" in
  */*) ;;
  *) swept=1 ;;
esac
case "$walk" in
  *rg*--no-ignore*|*rg*\ -uuu*|*rg*\ -uu*|*rg*\ -u*) swept=1 ;;
esac
[ "$swept" = 1 ] || exit 0

# …unless the target is a known non-store part of the repo: a TOKEN that is exactly such
# a name, not an option, not a `!glob`, not the value of a glob/exclude/type flag
# (`rg jane -g '!node_modules'` is still a sweep). An explicit `.` / `./` target is a
# sweep whatever else is on the line (`grep -rn jane . --exclude-dir=src`).
case "$walk" in
  *\ .|*\ .\ *|*\ ./|*\ ./\ *) ;;
  *)
    known=0; prev=""
    IFS=$' \t\n' read -r -d '' -a toks <<<"$wr"
    for tk in ${toks[@]+"${toks[@]}"}; do
      tk="${tk#./}"
      case "$tk" in
        -*|\!*) ;;
        src|skills|scripts|docs|connectors|.claude|.codex|.agents|.github|node_modules|package.json|tsconfig*|README*)
          case "$prev" in
            -g|-e|-t|-T|-f|-m|-A|-B|-C|-d|-j|--glob|--iglob|--exclude|--exclude-dir|--include|--include-dir|--type|--type-not|--max-depth|--maxdepth|--ignore-file|-name|-iname|-path|-regex) ;;
            *) known=1 ;;
          esac ;;
      esac
      prev="$tk"
    done
    if [ "$known" = 1 ]; then exit 0; fi ;;
esac

deny_sweep
