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
        if (esc) { out = out (c == "n" ? "\n" : (c == "t" ? "\t" : c)); esc = 0; continue }   # JSON escapes: \n \t \" \\ \/
        if (c == "\\") { esc = 1; continue }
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
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Same rule, different tool: don't hand-search the memory store from the shell (grep/rg/find/cat/ls/head/awk over memory/, memory-graphs/, or .index/). It misses semantic matches, returns no ranking, and hides superseded/resolved chain status — a stale entry looks current. Recall via the CLI instead:\n  npx tsx src/cli.ts recall \"<question form>\" \"<keyword form>\" \"<entity form>\" [--person X] [--type Y] [--since DATE] [--format json]\n  npx tsx src/cli.ts person <slug>   |   npx tsx src/cli.ts list [filters]\nAdd --complete when the answer must be exhaustive. Then open the specific files that result cites with the Read tool — not cat.\n(A commit or PR message that only MENTIONS a store: pass it on stdin with git commit -F - <<'EOF' ... EOF or gh pr create --body-file - <<'EOF' ... EOF — that heredoc command must stand alone, so run git add as a separate command; the -m \"$(cat <<EOF ...)\" form is always matched whole.)"}}
JSON
  exit 0
}

deny_sweep() {
  cat <<'JSON'
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"That's an unscoped recursive search of the current tree — it walks straight into the memory store even though it never names it, which is exactly how hand-search happens in practice. It misses semantic matches, returns no ranking, and hides superseded/resolved chain status.\nLooking for MEMORIES? Use the CLI:\n  npx tsx src/cli.ts recall \"<question form>\" \"<keyword form>\" \"<entity form>\" [--person X] [--type Y] [--since DATE]\n  npx tsx src/cli.ts person <slug>   |   npx tsx src/cli.ts list [filters]\nLooking for CODE? This rule matched a recursive grep/rg/find whose path is \".\" or has no \"/\". Give an explicit path with a \"/\" (src/, skills/, scripts/, ~/.claude/workflows) and the same command passes; do not retry it unchanged."}}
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

# ---------------------------------------------------------------------------
# Matching DATA is not hand-search. The stages below match TEXT, so a
# commit message, an echo note or a heredoc body that merely MENTIONS "memory" next to a
# word like cat / ls used to deny a harmless command. The text rules stay exactly as they
# were and still run first on the whole command. Only when they would DENY does a small
# shell reader (the Python below) look again, and it can take out ONLY this data, an
# allowlist, nothing else:
#   - the quoted strings given to `echo` / `printf`, when their output is not piped on;
#   - the quoted -m / --message values of `git commit|tag|notes|merge|revert|stash|cherry-pick`
#     (never `git -c`, `-F FILE`, and never a `"$(cat <<'W' ...)"` value);
#   - the quoted --body / --title / --notes values of
#     `gh (issue|pr|release) (create|comment|edit|review)`.
# A command that writes anywhere but a plain data file (the rule of the heredoc-to-file
# shape above), /dev/null or a descriptor keeps its text.
# Every other verb (python, node, sh, caffeinate, uv, env, unknown programs, any other gh
# subcommand) keeps all of its text, so the old rules apply to it in full. The second
# look matches store paths and the unscoped-sweep rule on what is left; the "is there a
# read verb at all" gate still looks at the whole command, as before. It can only turn a
# deny into an allow. It gives up (the old verdict stands) on anything it does not model
# exactly: a shell or runner (sh, bash, eval, source, xargs, ssh, env, sudo, time ...), a
# group or subshell, a heredoc inside $( ), $(( )),
# <( ), $'..', an unquoted heredoc whose body expands, CR, NUL or the separator byte, more
# than 32 KB, a pipe after a message substitution, and a command that writes a file with
# relaxed text and also names that file elsewhere, builds a word with a glob, a variable
# or a substitution. Needs python3 (and jq, which decodes the payload).
# ---------------------------------------------------------------------------
MGS_RS=$'\x1e'
IFS= read -r -d '' MGS_PY <<'MGS_PYEOF'
import os
import re
import signal
import sys

# Reads a Bash command and prints the command with the text that is only DATA taken out, so the memory-search guard
# does not match words in it. "Data" is an allowlist, nothing else is ever taken out:
#   - the quoted strings given to `echo` / `printf` (when their output is not piped on);
#   - the quoted -m / --message values of `git commit|tag|notes|merge|revert|stash|cherry-pick`;
#   - the quoted --body / --title / --notes values of `gh (issue|pr|release) (create|comment|edit|review)`;
# A heredoc body is never taken out here (upstream merge, 22 Dec 2026): only the whole-command shape B of strip_heredoc_bodies does that.
# A segment that writes anywhere but a plain data file (see data_file_ok), /dev/null or a descriptor keeps its text.
# Output: "SPLIT" RS residual. Anything this reader cannot model exactly (or any input holding RS, CR, NUL or over 32 KB)
# prints nothing: the caller then keeps the old whole-text verdict. The residual is the command with those spans replaced
# by a placeholder, so it is never longer than the command and holds no text the command did not hold.
RS = "\x1e"
MAX_LEN = 32768
REPO_TOP = False         # the command runs from the repo top level (set from MGS_CWD / MGS_ROOT in main)
REPO_ROOT = ""           # the physical repo top level (realpath of MGS_ROOT), set in main
CWD = ""                 # the physical cwd of the command (realpath of MGS_CWD), set in main
TMP_DIRS = ("/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/")
# Named runners are also write verbs. Keep shell syntax and prefixes separate.
RUNNERS = set("sh|bash|zsh|dash|ksh|fish|csh|tcsh|eval|source|xargs|parallel|ssh|watch|su|docker|podman|kubectl|tmux|screen|script|at|batch|osascript|sandbox-exec|launchctl".split("|"))
SINK = RUNNERS | {".",
        "trap", "alias", "coproc", "for", "while", "until", "case", "select", "function", "in", "let", "declare", "typeset",
        "if", "then", "else", "elif", "fi", "do", "done", "esac", "{", "}", "!", "[[", "time", "builtin", "command", "exec", "env", "sudo"}
GIT_SUBS = {"commit", "tag", "notes", "merge", "revert", "stash", "cherry-pick"}
GH_AREAS = {"issue", "pr", "release"}
GH_ACTIONS = {"create", "comment", "edit", "review"}
GH_VALUE_FLAGS = {"--body", "-b", "--title", "-t", "--notes", "-n"}
ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*\+?=")
WS = " \t\n"
CASE_RE = re.compile(r"(?:^|[\s;&|(])case[\s]")


class Bail(Exception):
    pass


def dq_simple(inner):
    """True when a double-quoted string holds no command substitution: no $( and no unescaped backtick (a backslash escapes the next character)."""
    k, n = 0, len(inner)
    while k < n:
        c = inner[k]
        if c == "\\":
            k += 2
            continue
        if c == "`" or (c == "$" and inner.startswith("(", k + 1)):
            return False
        k += 1
    return True


class Piece:
    """A span of the command that may be replaced by a placeholder (`dropped`)."""
    __slots__ = ("raw", "repl", "dropped", "exp")

    def __init__(self, raw, repl, exp):
        self.raw = raw
        self.repl = repl
        self.dropped = False
        self.exp = exp           # holds a $ or a backtick

    def text(self):
        return self.repl if self.dropped else self.raw


class Word:
    def __init__(self):
        self.parts = []          # str | Piece, in order
        self.pieces = []         # the droppable quoted strings in it
        self.plain = True        # only unquoted, unescaped, expansion-free characters
        self.literal_ok = True   # its value is known (no expansion, no glob)
        self.lit = []
        self.exp = False         # an expansion outside the droppable pieces
        self.glob = False        # an unquoted * ? [ {
        self.esc = False         # a backslash outside quotes

    def text(self):
        return "".join(p.text() if isinstance(p, Piece) else p for p in self.parts)

    def value(self):
        return "".join(self.lit) if self.literal_ok else None

    def plain_value(self):
        return "".join(self.lit) if (self.plain and self.literal_ok) else None

    def has_prefix(self, prefix):
        """True when the word starts with these exact unquoted characters."""
        head = self.parts[:len(prefix)]
        return len(head) == len(prefix) and all(isinstance(p, str) for p in head) and "".join(head) == prefix

    def expands(self):
        return self.exp or any(p.exp and not p.dropped for p in self.pieces)


class Seg:
    def __init__(self):
        self.words = []
        self.redirs = []         # (operator, Word | None)
        self.heredocs = []       # (quoted, body Piece | None)
        self.piped = False
        self.assign = False
        self.assigns = []        # names assigned in front of the verb
        self.assign_words = []


class Lexer:
    def __init__(self, s):
        self.s = s
        self.n = len(s)
        self.out = []            # str | Piece
        self.pending = []        # heredocs waiting for their body: (word, quoted, seg)
        self.cuts = []           # (start, end, body) heredoc bodies inside $( )
        self.segs = []

    # ---- scanning helpers ------------------------------------------------------------------------------------------
    def skip_sq(self, j):
        e = self.s.find("'", j + 1)
        if e < 0:
            raise Bail()
        return e

    def skip_dq(self, j):
        """j at an opening double quote; returns the index of the closing one. A $( ) or backtick inside is skipped, not analysed."""
        s = self.s
        k = j + 1
        while k < self.n:
            c = s[k]
            if c == "\\":
                k += 2
            elif c == '"':
                return k
            elif c == "$" and s.startswith("(", k + 1):
                k = self.skip_cmdsub(k + 2)
            elif c == "`":
                k = self.skip_bt(k) + 1
            else:
                k += 1
        raise Bail()

    def skip_cmdsub(self, j):
        """j just after `$(`; returns the index just after the matching `)`. A comment, arithmetic or a heredoc other than the canonical one: Bail."""
        s = self.s
        if s.startswith("(", j):
            raise Bail()
        depth = 1
        k = j
        while k < self.n:
            c = s[k]
            if c == "'":
                k = self.skip_sq(k) + 1
            elif c == '"':
                k = self.skip_dq(k) + 1
            elif c == "\\":
                k += 2
            elif c == "`":
                k = self.skip_bt(k) + 1
            elif c == "(":
                depth += 1
                k += 1
            elif c == ")":
                depth -= 1
                k += 1
                if depth == 0:
                    if CASE_RE.search(s[j:k - 1]):
                        raise Bail()
                    return k
            elif c == "<" and s.startswith("<", k + 1):
                k = self.cmdsub_heredoc(j, k, depth)
            elif c == "#" and (k == j or s[k - 1] in " \t\n;&|("):
                raise Bail()
            elif c == "$" and s.startswith("'", k + 1):
                raise Bail()
            else:
                k += 1
        raise Bail()

    def cmdsub_heredoc(self, j, k, depth):
        """k at `<<` inside a $( ) that began at j. Only the canonical form is read: `$(cat <<'WORD'` + newline, body lines, a line that is exactly WORD, and the next
        line starting with `)`; no body line starts with WORD. The body is recorded; anything else gives up. Returns the index of that `)`."""
        s = self.s
        if depth != 1 or s[j:k].strip() != "cat" or s.startswith("<<<", k) or s.startswith("<<-", k):
            raise Bail()
        m = re.match(r"<<(?:'([A-Za-z_][A-Za-z0-9_]*)'|\"([A-Za-z_][A-Za-z0-9_]*)\")\n", s[k:])
        if not m:
            raise Bail()
        word = m.group(1) or m.group(2)
        pos = k + m.end()
        start = pos
        body = []
        while True:
            e = s.find("\n", pos)
            if e < 0:
                raise Bail()
            line = s[pos:e]
            if line == word:
                break
            if line.startswith(word):
                raise Bail()
            body.append(line)
            pos = e + 1
        after = e + 1
        if not s.startswith(")", after):
            raise Bail()
        self.cuts.append((start, after, "\n".join(body), j))
        return after

    def skip_bt(self, j):
        """j at an opening backtick; returns the index of the closing one."""
        s = self.s
        k = j + 1
        while k < self.n:
            c = s[k]
            if c == "\\":
                k += 2
            elif c == "`":
                return k
            elif c == "<" and s.startswith("<", k + 1):
                raise Bail()
            else:
                k += 1
        raise Bail()

    # ---- the main scan ---------------------------------------------------------------------------------------------
    def run(self):
        s, n = self.s, self.n
        out = self.out
        seg = Seg()
        self.segs.append(seg)
        cur = [None]             # the word being read
        rop = [None]             # the redirect operator waiting for its target word

        def word():
            if cur[0] is None:
                cur[0] = Word()
            return cur[0]

        def end_word():
            w = cur[0]
            if w is None:
                return
            cur[0] = None
            if rop[0] is not None:
                seg.redirs.append((rop[0], w))
                rop[0] = None
                return
            if not seg.words and ASSIGN_RE.match("".join(p if isinstance(p, str) else p.raw for p in w.parts)):
                seg.assign = True
                seg.assign_words.append(w)
                seg.assigns.append("".join(p if isinstance(p, str) else p.raw for p in w.parts).split("=", 1)[0])
                return
            if not seg.words:
                v = w.plain_value()
                if v is None:
                    v = w.value()
                base = (v or "").rsplit("/", 1)[-1] if v is not None else None
                if base in SINK or v in SINK:
                    raise Bail()
            seg.words.append(w)

        def new_seg(piped=False):
            nonlocal seg
            end_word()
            if rop[0] is not None:
                raise Bail()
            if piped:
                seg.piped = True
            seg = Seg()
            self.segs.append(seg)

        def emit(text):
            out.append(text)

        def redirect(i):
            """An operator at i (< > or &>): returns the index after it. A heredoc is registered (its body is read at the next newline)."""
            c = s[i]
            w = cur[0]
            if w is not None and w.plain and all(isinstance(p, str) for p in w.parts) and "".join(w.parts).isdigit():     # `2>`: the number is a file descriptor, not a word
                cur[0] = None
            else:
                end_word()
            if rop[0] is not None:
                raise Bail()
            if s.startswith("<<<", i):
                emit("<<<")
                rop[0] = "<<<"
                return i + 3
            if s.startswith("<<-", i):
                raise Bail()
            if s.startswith("<<", i):
                j = i + 2
                while j < n and s[j] in " \t":
                    j += 1
                if j >= n:
                    raise Bail()
                if s[j] in "'\"":
                    e = s.find(s[j], j + 1)
                    if e < 0:
                        raise Bail()
                    wd = s[j + 1:e]
                    quoted = True
                    nxt = e + 1
                else:
                    m = re.match(r"[A-Za-z_][A-Za-z0-9_]*", s[j:])
                    if not m:
                        raise Bail()
                    wd = m.group(0)
                    quoted = False
                    nxt = j + len(wd)
                if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", wd):
                    raise Bail()
                if nxt < n and s[nxt] not in " \t\n;|&<>()":
                    raise Bail()
                self.pending.append((wd, quoted, seg))
                emit(s[i:nxt])
                return nxt
            if s.startswith("<(", i) or s.startswith(">(", i):
                raise Bail()
            j = i + 1
            if c == "&":
                j = i + 2
                if s.startswith(">", j):
                    j += 1
            elif c == ">":
                if j < n and s[j] in ">&|":
                    j += 1
            else:
                if j < n and s[j] in "&>":
                    j += 1
            op = s[i:j]
            emit(op)
            rop[0] = op
            return j

        i = 0
        while i < n:
            c = s[i]
            if c in " \t":
                end_word()
                emit(c)
                i += 1
            elif c == "\n":
                new_seg()
                emit("\n")
                i += 1
                if self.pending:
                    i = self.read_bodies(i)
            elif c == "\\":
                if i + 1 < n and s[i + 1] == "\n":
                    emit("\\\n")
                    i += 2
                    continue
                if i + 1 >= n:
                    raise Bail()
                w = word()
                emit(s[i:i + 2])
                w.parts.append(s[i:i + 2])
                w.plain = False
                w.literal_ok = False
                w.esc = True
                i += 2
            elif c == "'":
                e = self.skip_sq(i)
                w = word()
                p = Piece(s[i:e + 1], "'_'", False)
                out.append(p)
                w.parts.append(p)
                w.pieces.append(p)
                w.plain = False
                w.lit.append(s[i + 1:e])
                i = e + 1
            elif c == '"':
                first = len(self.cuts)
                e = self.skip_dq(i)
                inner = s[i + 1:e]
                w = word()
                w.plain = False
                if len(self.cuts) > first:
                    # canonical `"$(cat <<'W' ... W )"` and nothing else in the quotes: the body is a message
                    # Merge of upstream 1a4f576 (22 Dec 2026): the `-m "$(cat <<'W' ... )"` form is NEVER taken out. bash 3.2 and /bin/sh look
                    # for the closing `)` inside the body, so upstream refuses the whole form; a message goes on stdin instead (`-F -` /
                    # `--body-file -`, the heredoc shape B of strip_heredoc_bodies above).
                    eol = s.find("\n", e)
                    if "|" in s[e + 1:(n if eol < 0 else eol)]:
                        raise Bail()                 # a pipe after the closing quote: keep the old verdict
                    w.exp = True
                    emit(s[i:e + 1])
                    w.parts.append(s[i:e + 1])
                    w.literal_ok = False
                elif dq_simple(inner):
                    has_exp = "$" in inner or "\\" in inner
                    p = Piece(s[i:e + 1], '"_"', "$" in inner)
                    out.append(p)
                    w.parts.append(p)
                    w.pieces.append(p)
                    if has_exp:
                        w.literal_ok = False
                    else:
                        w.lit.append(inner)
                else:
                    emit(s[i:e + 1])
                    w.parts.append(s[i:e + 1])
                    w.exp = True
                    w.literal_ok = False
                i = e + 1
            elif c == "`":
                e = self.skip_bt(i)
                w = word()
                emit(s[i:e + 1])
                w.parts.append(s[i:e + 1])
                w.plain = False
                w.literal_ok = False
                w.exp = True
                i = e + 1
            elif c == "$":
                nxt = s[i + 1] if i + 1 < n else ""
                if nxt == "(":
                    e = self.skip_cmdsub(i + 2)
                    raw = s[i:e]
                elif nxt == "{":
                    e = s.find("}", i + 2)
                    if e < 0:
                        raise Bail()
                    raw = s[i:e + 1]
                    if any(ch in raw for ch in ("'", '"', "`", "$(", "\\")):
                        raise Bail()
                    e += 1
                elif nxt in ("'", '"'):
                    raise Bail()
                else:
                    raw = c
                    e = i + 1
                w = word()
                emit(raw)
                w.parts.append(raw)
                w.plain = False
                w.literal_ok = False
                w.exp = True
                i = e
            elif c == "#" and cur[0] is None:
                e = s.find("\n", i)
                if e < 0:
                    e = n
                emit(s[i:e])
                i = e
            elif c in ";|&":
                if c == "&" and s.startswith(">", i + 1):
                    i = redirect(i)
                    continue
                end_word()
                j = i + 1
                piped = False
                if c in "&|" and j < n and s[j] == c:
                    j += 1
                elif c == "|":
                    piped = True
                    if s.startswith("&", j):
                        j += 1
                elif c == ";" and j < n and s[j] in ";&":
                    j += 1
                emit(s[i:j])
                new_seg(piped)
                i = j
            elif c in "()":
                raise Bail()                          # a group or a subshell: its output can be piped or run as a whole
            elif c in "<>":
                i = redirect(i)
            else:
                w = word()
                emit(c)
                w.parts.append(c)
                w.lit.append(c)
                if c in "*?[{":
                    w.glob = True
                    w.literal_ok = False
                i += 1
        end_word()
        if self.pending or rop[0] is not None:
            raise Bail()

    def read_bodies(self, pos):
        s, n = self.s, self.n
        for wd, quoted, seg in self.pending:
            start = pos
            while True:
                e = s.find("\n", pos)
                last = e < 0
                if last:
                    e = n
                line = s[pos:e]
                if line == wd:
                    break
                if line.startswith(wd) or last:
                    raise Bail()
                if not quoted and any(ch in line for ch in ("$", "`", "\\")):
                    raise Bail()
                pos = e + 1
            body = s[start:pos]
            if body:
                p = Piece(body, "_\n", False)
                self.out.append(p)
                seg.heredocs.append((quoted, p))
            else:
                seg.heredocs.append((quoted, None))
            self.out.append(wd)
            if e < n:
                self.out.append("\n")
            pos = e + 1
        self.pending = []
        return min(pos, n)

    # ---- what may go ---------------------------------------------------------------------------------------------
    def decide(self):
        """Marks the droppable pieces of every segment; returns (how many were marked, the files written by a segment that dropped something)."""
        targets = []
        total = 0
        for seg in self.segs:
            if seg.assign or seg.piped or not seg.words:
                continue
            verb = seg.words[0].plain_value()
            if verb not in ("echo", "printf", "git", "gh"):
                continue
            outs = self.outputs(seg)
            if outs is None:
                continue
            before = self.dropped_in(seg)
            if verb in ("echo", "printf"):
                for w in seg.words[1:]:
                    for p in w.pieces:
                        p.dropped = True
            elif verb == "git":
                self.git(seg)
            else:
                self.gh(seg)
            if self.dropped_in(seg) > before:
                targets.extend(outs)
                total += 1
        return total, targets

    def outputs(self, seg):
        """The files a segment writes, or None when it writes anywhere but a plain data file, /dev/null or a numbered descriptor."""
        files = []
        for op, w in seg.redirs:
            if not op.startswith((">", "&>")):
                continue
            t = w.value() if w is not None and not w.expands() else None
            if t is None:
                return None
            if t == "/dev/null" or (t.isdigit() and op.endswith("&")) or (t == "-" and op.endswith("&")):
                continue
            if not data_file_ok(t):
                return None
            files.append(t)
        return files

    @staticmethod
    def dropped_in(seg):
        return sum(1 for w in seg.words for p in w.pieces if p.dropped) + sum(1 for _, p in seg.heredocs if p is not None and p.dropped)

    @staticmethod
    def drop_pieces(w):
        for p in w.pieces:
            p.dropped = True

    @staticmethod
    def drop_heredocs(seg):
        """No-op since the merge of upstream (22 Dec 2026): a heredoc message body is taken out ONLY by the whole-command shape B of
        strip_heredoc_bodies (`git commit ... -F - <<'W'`, `gh pr|issue create|edit ... --body-file - <<'W'`, one heredoc, nothing else
        in the command). This reader never relaxes a heredoc body itself, so it cannot be looser than that shape."""
        return

    def git(self, seg):
        w = seg.words
        k = 1
        if k < len(w) and w[k].plain_value() == "-C":        # -C PATH is the only option read before the subcommand (-c runs commands)
            k += 2
        if k >= len(w) or w[k].plain_value() not in GIT_SUBS:
            return
        k += 1
        while k < len(w):
            a = w[k].plain_value()
            if a is None:
                if w[k].has_prefix("--message="):
                    self.drop_pieces(w[k])
                k += 1
                continue
            if a in ("-m", "--message") or re.fullmatch(r"-[A-Za-z]*m", a):
                if k + 1 < len(w):
                    self.drop_pieces(w[k + 1])
                k += 2
            elif a in ("-F", "--file") and k + 1 < len(w) and w[k + 1].plain_value() == "-":
                self.drop_heredocs(seg)
                k += 2
            elif a == "--file=-":
                self.drop_heredocs(seg)
                k += 1
            else:
                k += 1

    def gh(self, seg):
        w = seg.words
        if len(w) < 3 or w[1].plain_value() not in GH_AREAS or w[2].plain_value() not in GH_ACTIONS:
            return
        k = 3
        while k < len(w):
            a = w[k].plain_value()
            if a is None:
                if any(w[k].has_prefix(f + "=") for f in ("--body", "--title", "--notes")):
                    self.drop_pieces(w[k])
                k += 1
                continue
            if a in GH_VALUE_FLAGS:
                if k + 1 < len(w):
                    self.drop_pieces(w[k + 1])
                k += 2
            elif a in ("--body-file", "-F") and k + 1 < len(w) and w[k + 1].plain_value() == "-":
                self.drop_heredocs(seg)
                k += 2
            elif a == "--body-file=-":
                self.drop_heredocs(seg)
                k += 1
            else:
                k += 1

    def residual(self):
        return "".join(x.text() if isinstance(x, Piece) else x for x in self.out)


def plain_segs_ok(segs):
    for g in segs:
        if g == "" or g == ".." or (g.startswith(".") and g != ".") or g in ("site-packages", "dist-packages", "node_modules"):
            return False
    return True


def data_file_ok(t):
    """A plain data file (.md .txt .csv .log) that nothing runs: under a temp dir, or repo-relative when the command runs from the repo top level. The same rule
    as the heredoc-to-file shape of this hook (`cat > FILE <<'WORD'`), including its symlink and hard-link checks: the path is RESOLVED (symlinks followed) and
    the resolved path must be in the same place (under a temp dir, or inside the repo and outside a store), plain, and still a data file; an existing file with
    more than one hard link is refused (same inode as some other file)."""
    if not re.fullmatch(r"[A-Za-z0-9_@%+,:./~-]+", t) or not re.search(r"[A-Za-z0-9_]\.(md|txt|csv|log)$", t) or t.startswith("-") or "~" in t:
        return False
    segs = t.split("/")
    if t.startswith("/"):
        if not t.startswith(TMP_DIRS):
            return False
        segs = segs[1:]
    elif not REPO_TOP:
        return False
    if not plain_segs_ok(segs):
        return False
    try:
        rp = os.path.realpath(t if t.startswith("/") else os.path.join(CWD, t))
    except (OSError, ValueError):
        return False
    if not re.search(r"[A-Za-z0-9_]\.(md|txt|csv|log)$", rp):
        return False
    if t.startswith("/"):
        tmp = next((d for d in TMP_DIRS if rp.startswith(d)), None)
        if tmp is None or not plain_segs_ok(rp[len(tmp):].split("/")):
            return False
    else:
        pre = REPO_ROOT + "/"
        if not REPO_ROOT or not rp.startswith(pre):
            return False
        rel = rp[len(pre):].split("/")
        if not plain_segs_ok(rel) or any(g in ("memory", "memory-public", "memory-graphs") for g in rel):
            return False
    try:
        st = os.lstat(rp)
    except FileNotFoundError:
        return True
    except OSError:
        return False
    if os.path.islink(rp) or not (os.path.isfile(rp)) or st.st_nlink > 1:
        return False
    return True


def split(cmd):
    """The command with its data taken out, or None when it cannot be read exactly (the caller then keeps the old verdict)."""
    if "\r" in cmd or "\x00" in cmd or RS in cmd or len(cmd) > MAX_LEN:
        return None
    lx = Lexer(cmd)
    try:
        lx.run()
        dropped, targets = lx.decide()
        if dropped:
            check_verbs(lx)
        if targets:
            check_written(lx, targets)
    except Bail:
        return None
    return lx.residual()


# Text that was taken out is never data a later step can run: when anything was taken out, every verb of the command must be one that runs nothing it is given, and no
# kept word may be built by the shell (a variable, a substitution, a backtick, a glob, a brace). A stored commit message could otherwise be read back
# (`git log --format=%B | caffeinate sh`, `cat $(git log -1 --format=%B)`) and run. No env assignment, no export, no readers with a program hook (rg --pre, sed e/w, sort
# --compress-program, git grep -O).
SAFE_VERBS = {"echo", "printf", "git", "gh", "cd", "ls", "cat", "head", "tail", "wc", "uniq", "grep", "tr", "cut", "diff", "mkdir", "touch", "rm", "mv", "cp", "chmod",
              "date", "true", "false", "pwd", "test", "sleep"}
GIT_OK = {"add", "commit", "tag", "notes", "merge", "revert", "stash", "cherry-pick", "status", "diff", "log", "show", "push", "pull", "fetch", "checkout", "switch", "branch",
          "rev-parse", "remote", "reset", "restore", "rm", "mv"}
GH_OK = {"issue", "pr", "release", "auth", "repo", "run", "label"}
GIT_BAD_WORDS = ("--upload-pack", "--receive-pack", "--exec", "--ext-diff", "alias.", "core.", "--config", "--git-dir", "--work-tree", "--namespace", "--super-prefix",
                 "--format", "--pretty", "-O", "--open-files-in-pager", "--textconv", "--no-index")


def check_verbs(lx):
    for seg in lx.segs:
        if seg.assign:
            raise Bail()
        words = list(seg.words) + [w for _, w in seg.redirs if w is not None]
        for x in words:
            if x.expands():
                raise Bail()
        w = seg.words
        if not w:
            continue
        verb = w[0].plain_value()
        if verb not in SAFE_VERBS:
            raise Bail()
        if verb not in ("echo", "printf"):
            for x in w[1:]:
                if any(ch in x.text() for ch in "*?[{"):
                    raise Bail()
        if verb == "printf" and any(x.plain_value() == "-v" for x in w[1:]):
            raise Bail()
        if verb == "git":
            k = 1
            if k < len(w) and w[k].plain_value() == "-C":
                k += 2
            if k >= len(w) or w[k].plain_value() not in GIT_OK:
                raise Bail()
            for x in w[1:]:
                t = x.text()
                if any(b in t for b in GIT_BAD_WORDS):
                    raise Bail()
        elif verb == "gh":
            if len(w) < 2 or w[1].plain_value() not in GH_OK:
                raise Bail()
            for x in w[1:]:
                if x.text() in ("--editor", "-e", "--web", "-w"):
                    raise Bail()


def check_written(lx, targets):
    """A relaxed segment writes a file: nothing else in the command may be able to run that file (every verb is already known to run nothing, see check_verbs). The file's
    name must not appear anywhere else (quoted or not), and no other word may be built by the shell (a glob, a brace, a variable, a substitution, a backslash)."""
    names = set()
    for t in targets:
        base = t.rstrip("/").rsplit("/", 1)[-1]
        if not base:
            raise Bail()
        names.add(base)
    for seg in lx.segs:
        if seg.assign:
            raise Bail()
        words = [w for w in seg.words]
        for op, w in seg.redirs:
            if w is None:
                continue
            if op in (">", ">>", "&>", "&>>", ">|", ">&") and w.value() in targets:
                continue
            words.append(w)
        for w in words:
            lit = w.value() or ""
            if w.glob or w.esc or w.expands() or any(b in w.text() or b in lit for b in names):
                raise Bail()


def main():
    global REPO_TOP, REPO_ROOT, CWD
    signal.signal(signal.SIGALRM, lambda *a: sys.exit(3))
    signal.alarm(3)
    try:
        cwd, root = os.environ.get("MGS_CWD", ""), os.environ.get("MGS_ROOT", "")
        REPO_TOP = bool(cwd and root and os.path.realpath(cwd) == os.path.realpath(root))
        REPO_ROOT = os.path.realpath(root) if root else ""
        CWD = os.path.realpath(cwd) if cwd else ""
    except Exception:
        REPO_TOP = False
    cmd = sys.stdin.buffer.read().decode("utf-8", "surrogateescape")
    r = split(cmd)
    if r is None:
        return 0
    sys.stdout.buffer.write(("SPLIT" + RS + r).encode("utf-8", "surrogateescape"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
MGS_PYEOF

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

# mgs_verdict FULL RESIDUAL -> prints allow | bash | sweep.
# The "is there a read verb" gate looks at FULL (the command as written); the store and
# sweep rules look at RESIDUAL (FULL with the data taken out). Both the same: the
# whole-text verdict this hook always gave.
mgs_verdict() {
  local full="$1" cmd="$2" walk rec ws q re_store flag_end re_short re_long re_dir re_ls swept

  # Sanctioned retrieval: any memory-CLI invocation passes untouched. This also
  # keeps the repo's own path (…/personal-memory/src/cli.ts) from tripping the
  # store patterns below.
  case "$cmd" in
    *cli.ts*) if mgs_cli_only "$cmd"; then echo allow; return; fi ;;
  esac

  # Stage 1 — is there a filesystem search / bulk-read verb at all? Plain git
  # inspection (`git -C memory log|status|diff`) carries none and passes;
  # `git grep` does not.
  case "$full" in
    *grep*|*rg\ *|*fd\ *|*ag\ *|*ack*|*find\ *|*cat\ *|*head\ *|*tail\ *|*less\ *|*more\ *|*ls\ *|*awk*|*sed\ *|*wc\ *|*sort\ *|*xargs*|*tree*) ;;
    *) echo allow; return ;;
  esac

  # Stage 2a — does it name a store outright? "/memory/" (with slashes) rather
  # than a bare "memory/", so "personal-memory/src" does not match.
  case " $cmd " in
    *memory/entries*|*memory/summaries*|*memory-graphs/*|*memory-public/*|*/memory/*|*\ memory/*|*.index/*) echo bash; return ;;
  esac
  # A bare store path can end at a shell operator or a line break.
  re_store="(^|[[:space:];&|()<>\`])(\\./)?memory([[:space:];&|()<>\`]|$)"
  if [[ $cmd =~ $re_store ]]; then echo bash; return; fi

  # Stage 2b — an UNSCOPED whole-tree sweep never names the store but walks
  # into it anyway (`grep -rli "jane doe" .`, `rg jane`, `find . -name …`).
  # This is the same shape the Grep/Glob branch denies on an empty `path`, and
  # it is the form hand-search actually takes in practice.
  #
  # Only the segment BEFORE the first pipe reads the filesystem; anything after
  # one is filtering stdin (`git log | grep foo`). Note this must not be a blunt
  # "contains a pipe → allow": `grep -rli jane . | head` walks the tree and then
  # pipes the result onward, which is still a sweep.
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

  # Is it recursive? rg/ag/ack/fd/find always are. grep (any *grep* verb: ggrep,
  # ugrep, `git grep`…) only with a WHOLE option token — a short cluster that
  # holds r/R, --rec… / --der… (abbreviations of --recursive /
  # --dereference-recursive) or `-d recurse` — never with an "r" that merely sits
  # in a path or pattern (`grep -o x ~/.cache/some-board/f.md`). ls only with a
  # whole -…R… / --recursive token. Plain [[ =~ ]] over the walk text: linear in
  # its size. A quoted pattern holding " -r " is a false deny, which fails closed.
  rec=0
  # Recursion flags are matched on the walk text with quotes and backslashes
  # removed: `grep -''r`, `-\r`, `-"r"` all reach the shell as `-r`. Removing
  # characters only adds denies (fail closed). `ag` counts only as a command word
  # (not the tail of `git tag `).
  wr="$(printf '%s' "$walk" | sed "s/[\"'\\\\]//g")"
  re_ag="(^|[[:space:];&(\`/])ag[[:space:]]"
  case "$walk" in
    *rg\ *|*fd\ *|*ack\ *|*find\ *) rec=1 ;;
  esac
  if [[ $wr =~ $re_ag ]]; then rec=1; fi
  ws='[[:space:]]'
  flag_end='([[:space:];)&|`]|$)'
  case "$walk" in
    *grep*)
      q="[\"']?"
      re_short="(^|$ws)$q-[A-Za-z0-9]*[rR]"
      re_long="(^|$ws)$q--(rec|der)[a-z-]*(=|$flag_end)"
      re_dir="(^|$ws)$q(-d$ws*|--d[a-z]*=|--d[a-z]*$ws+)${q}recurse$flag_end"
      if [[ $wr =~ $re_short ]] || [[ $wr =~ $re_long ]] || [[ $wr =~ $re_dir ]]; then rec=1; fi ;;
  esac
  case "$walk" in
    *ls\ *)
      re_ls="ls$ws+([^;&|]*$ws)?(-[A-Za-z]*R[A-Za-z]*|--recursive)$flag_end"
      if [[ $wr =~ $re_ls ]]; then rec=1; fi ;;
  esac
  [ "$rec" = 1 ] || { echo allow; return; }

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
  [ "$swept" = 1 ] || { echo allow; return; }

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
          src|skills|scripts|docs|connectors|.claude|.github|node_modules|package.json|tsconfig*|README*)
            case "$prev" in
              -g|-e|-t|-T|-f|-m|-A|-B|-C|-d|-j|--glob|--iglob|--exclude|--exclude-dir|--include|--include-dir|--type|--type-not|--max-depth|--maxdepth|--ignore-file|-name|-iname|-path|-regex) ;;
              *) known=1 ;;
            esac ;;
        esac
        prev="$tk"
      done
      if [ "$known" = 1 ]; then echo allow; return; fi ;;
  esac

  echo sweep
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
    have_cmd=0
    # Extraction failed outright (exotic payload, no jq, no awk) → match against
    # the raw payload rather than waving the call through.
    if [ -n "$cmd" ]; then
      # Match the command LINES only; heredoc bodies are data (see above). If
      # stripping yields nothing (no awk), keep the full text.
      hd_cwd="$(field .cwd)"
      hd_root="${CLAUDE_PROJECT_DIR:-}"
      stripped="$(printf '%s\n' "$cmd" | strip_heredoc_bodies)"
      [ -n "$stripped" ] && cmd="$stripped"
      have_cmd=1
    else
      cmd="$input"
    fi

    verdict="$(mgs_verdict "$cmd" "$cmd")"

    # The whole-text rules would deny: take the data out of the command (see the
    # reader above) and look again. Anything it cannot read exactly keeps the verdict
    # just computed; so does a result that does not have the expected shape.
    if [ "$verdict" != allow ] && [ "$have_cmd" = 1 ] && [ "${#cmd}" -le 32768 ] && command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
      split_root="${hd_root:-}"
      [ -n "$split_root" ] || split_root="$(dirname "${BASH_SOURCE[0]}")/../.."
      split_out="$(printf '%s' "$cmd" | MGS_CWD="${hd_cwd:-}" MGS_ROOT="$split_root" python3 -I -c "$MGS_PY" 2>/dev/null)"
      case "$split_out" in
        "SPLIT${MGS_RS}"*)
          split_rest="${split_out#"SPLIT${MGS_RS}"}"
          case "$split_rest" in
            *"$MGS_RS"*) ;;
            *) verdict="$(mgs_verdict "$cmd" "$split_rest")" ;;
          esac
          ;;
      esac
    fi

    case "$verdict" in
      bash) deny_bash ;;
      sweep) deny_sweep ;;
    esac
    ;;
esac

# Anything else is allowed: emit nothing, exit 0.
exit 0
