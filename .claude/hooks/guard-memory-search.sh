#!/usr/bin/env bash
# PreToolUse guard for Grep/Glob/Bash in the personal-memory repo.
#
# Memory recall MUST go through the semantic CLI (`npx tsx src/cli.ts recall`),
# not freestyle file search — keyword/file search misses semantic matches, has no
# ranking, and carries none of the timeline metadata (`⤷ superseded by`,
# `status: resolved by`), so a stale entry reads as current.
#
# This hook denies BOTH shapes of hand-discovery:
#   - Grep/Glob calls that would touch a store (i.e. not explicitly scoped to a
#     non-memory path), and
#   - shell searches/bulk reads issued through Bash (grep/rg/find/cat/ls/…) that
#     reference a store. The rule is about DISCOVERY, not about which tool
#     performs it — routing around Grep by shelling out is the same mistake.
#
# Reading specific files a recall cites is unaffected: this hook never matches
# the Read tool, and any `cli.ts` invocation passes untouched.

input="$(cat)"

# Field extraction must not depend on `jq`: this hook also runs in sandboxed /
# mounted environments (cowork VMs, containers) whose image may not ship it. A
# missing dependency used to make the script exit non-zero, which Claude Code
# treats as a non-blocking error — i.e. the guard silently ALLOWED everything.
# Fall back to awk (POSIX, present essentially everywhere), then to raw matching.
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
        if (esc) { out = out c; esc = 0; continue }
        if (c == "\\") { out = out c; esc = 1; continue }
        if (c == "\"") break
        out = out c
      }
      print out; exit
    }' 2>/dev/null
}

tool="$(field .tool_name)"

deny() {
  cat <<'JSON'
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Don't search the memory store with Grep/Glob — it misses semantic matches, returns no ranking, and hides superseded/resolved chain status (a stale entry looks current). Recall via the CLI instead:\n  npx tsx src/cli.ts recall \"<question form>\" \"<keyword form>\" \"<entity form>\" [--person X] [--type Y] [--since DATE] [--format json]\n  npx tsx src/cli.ts person <slug>   |   npx tsx src/cli.ts list [filters]\nAdd --complete when the answer must be exhaustive. Then Read only the files a recall result cites, and follow any \"superseded by\" pointer before answering. (To search CODE, scope this Grep/Glob to a non-memory path like src/.)"}}
JSON
  exit 0
}

deny_bash() {
  cat <<'JSON'
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Same rule, different tool: don't hand-search the memory store from the shell (grep/rg/find/cat/ls/head/awk over memory/, memory-graphs/, or .index/). It misses semantic matches, returns no ranking, and hides superseded/resolved chain status — a stale entry looks current. Recall via the CLI instead:\n  npx tsx src/cli.ts recall \"<question form>\" \"<keyword form>\" \"<entity form>\" [--person X] [--type Y] [--since DATE] [--format json]\n  npx tsx src/cli.ts person <slug>   |   npx tsx src/cli.ts list [filters]\nAdd --complete when the answer must be exhaustive. Then open the specific files that result cites with the Read tool — not cat.\n(A commit or PR message that only MENTIONS a store: pass it on stdin with git commit -F - <<'EOF' ... EOF or gh pr create --body-file - <<'EOF' ... EOF; the -m \"$(cat <<EOF ...)\" form is always matched whole.)"}}
JSON
  exit 0
}

deny_sweep() {
  cat <<'JSON'
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"That's an unscoped recursive search of the current tree — it walks straight into the memory store even though it never names it, which is exactly how hand-search happens in practice. It misses semantic matches, returns no ranking, and hides superseded/resolved chain status.\nLooking for MEMORIES? Use the CLI:\n  npx tsx src/cli.ts recall \"<question form>\" \"<keyword form>\" \"<entity form>\" [--person X] [--type Y] [--since DATE]\n  npx tsx src/cli.ts person <slug>   |   npx tsx src/cli.ts list [filters]\nLooking for CODE? Scope the command to a non-store path (src/, skills/, scripts/) instead of \".\"."}}
JSON
  exit 0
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
  local root cwdc rel=0 text first t1 t2 t3 ra="" rc="" alink=0 e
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
  first="${text%%$'\n'*}"
  read -r t1 t2 t3 _ <<<"$first"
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

case "$tool" in
  Grep|Glob)
    path="$(field .tool_input.path)"
    glob="$(field .tool_input.glob)"

    # Unscoped search (no path, or a filesystem/repo root) would sweep a store.
    case "$path" in
      ""|"."|"./"|"/") deny ;;
    esac
    if [ -n "${CLAUDE_PROJECT_DIR:-}" ]; then
      case "$path" in
        "$CLAUDE_PROJECT_DIR"|"$CLAUDE_PROJECT_DIR"/) deny ;;
      esac
    fi

    # A path inside any store — relative or absolute. Matched on path/glob only:
    # the search PATTERN is deliberately not inspected, so a legitimate code
    # search like Grep(pattern="memory leak", path="src/") still passes.
    case "$path" in
      memory|memory/*|./memory|./memory/*) deny ;;
      memory-public|memory-public/*|./memory-public|./memory-public/*) deny ;;
      memory-graphs|memory-graphs/*|./memory-graphs|./memory-graphs/*) deny ;;
      .index|.index/*|./.index|./.index/*) deny ;;
      */memory|*/memory/*) deny ;;
      */memory-public|*/memory-public/*) deny ;;
      */memory-graphs|*/memory-graphs/*) deny ;;
      */.index|*/.index/*) deny ;;
    esac
    case "$glob" in
      memory/*|memory-public/*|memory-graphs/*|.index/*) deny ;;
      */memory/*|*/memory-public/*|*/memory-graphs/*|*/.index/*) deny ;;
    esac
    ;;

  Bash)
    cmd="$(field .tool_input.command)"
    # Extraction failed outright (exotic payload, no jq, no awk) → match against
    # the raw payload rather than waving the call through.
    if [ -n "$cmd" ]; then
      # Match the command LINES only; heredoc bodies are data (see above). If
      # stripping yields nothing (no awk), keep the full text.
      hd_cwd="$(field .cwd)"
      hd_root="${CLAUDE_PROJECT_DIR:-}"
      stripped="$(printf '%s\n' "$cmd" | strip_heredoc_bodies)"
      [ -n "$stripped" ] && cmd="$stripped"
    else
      cmd="$input"
    fi

    # Sanctioned retrieval: any memory-CLI invocation passes untouched. This also
    # keeps the repo's own path (…/personal-memory/src/cli.ts) from tripping the
    # store patterns below.
    case "$cmd" in
      *cli.ts*) exit 0 ;;
    esac

    # Stage 1 — is there a filesystem search / bulk-read verb at all? Plain git
    # inspection (`git -C memory log|status|diff`) carries none and passes;
    # `git grep` does not.
    case "$cmd" in
      *grep*|*rg\ *|*ag\ *|*ack*|*find\ *|*cat\ *|*head\ *|*tail\ *|*less\ *|*more\ *|*ls\ *|*awk*|*sed\ *|*wc\ *|*sort\ *|*xargs*|*tree*) ;;
      *) exit 0 ;;
    esac

    # Stage 2a — does it name a store outright? "/memory/" (with slashes) rather
    # than a bare "memory/", so "personal-memory/src" does not match.
    case " $cmd " in
      *memory/entries*|*memory/summaries*|*memory-graphs/*|*memory-public/*|*/memory/*|*\ memory/*|*\ memory\ *|*.index/*) deny_bash ;;
    esac

    # Stage 2b — an UNSCOPED whole-tree sweep never names the store but walks
    # into it anyway (`grep -rli "jane doe" .`, `rg jane`, `find . -name …`).
    # This is the same shape the Grep/Glob branch denies on an empty `path`, and
    # it is the form hand-search actually takes in practice.
    #
    # Only the segment BEFORE the first pipe reads the filesystem; anything after
    # one is filtering stdin (`git log | grep foo`). Note this must not be a blunt
    # "contains a pipe → allow": `grep -rli jane . | head` walks the tree and then
    # pipes the result onward, which is still a sweep.
    walk="${cmd%%|*}"

    case "$walk" in
      *grep*\ -*[rR]*|*rg\ *|*ag\ *|*ack\ *|*find\ *|*ls\ -*R*) ;;
      *) exit 0 ;;
    esac

    # Scoped to somewhere concrete? A bare "." target, or no path at all, means
    # "sweep the current tree" — everything else names a real path and is fine.
    swept=0
    case "$walk" in
      *\ .|*\ .\ *|*\ ./*) swept=1 ;;
    esac
    case "$walk" in
      */*) ;;
      *) swept=1 ;;
    esac
    [ "$swept" = 1 ] || exit 0

    # …unless that path is a known non-store part of the repo.
    case "$walk" in
      *src*|*skills*|*scripts*|*docs*|*connectors*|*.claude*|*.github*|*node_modules*|*package.json*|*tsconfig*|*README*) exit 0 ;;
    esac

    deny_sweep
    ;;
esac

# Anything else is allowed: emit nothing, exit 0.
exit 0
