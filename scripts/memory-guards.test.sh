#!/usr/bin/env bash
# Tests for the PreToolUse guards in .claude/hooks/.
#
# The guards are the only thing standing between an agent and hand-searching or
# hand-writing the memory store, so their pattern matching is worth pinning down:
# a false negative silently reopens the hole, a false positive teaches agents to
# route around the guard.
#
# Each case pipes a synthetic PreToolUse payload into a guard and asserts whether
# a "deny" decision came back.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
search_guard="$repo_root/.claude/hooks/guard-memory-search.sh"
write_guard="$repo_root/.claude/hooks/guard-memory-write.sh"

failures=0
checks=0

# run_guard <guard> <json-payload> -> prints guard stdout
# The guard's own settings come only from the test: a CLAUDE_PROJECT_DIR or
# MEMORY_GUARD_STDIN_SCRIPTS inherited from the shell running the tests must not
# change a verdict. GUARD_ENV is one NAME=value to set for a case.
GUARD_ENV=""
run_guard() {
  printf '%s' "$2" | env -u CLAUDE_PROJECT_DIR -u MEMORY_GUARD_STDIN_SCRIPTS ${GUARD_ENV:+"$GUARD_ENV"} bash "$1"
}

# expect <deny|allow> <guard> <label> <json-payload>
expect() {
  local want="$1" guard="$2" label="$3" payload="$4"
  local out got
  checks=$((checks + 1))
  out="$(run_guard "$guard" "$payload")"
  case "$out" in
    *'"permissionDecision":"deny"'*) got=deny ;;
    *) got=allow ;;
  esac
  if [ "$got" != "$want" ]; then
    printf '  ✗ %s\n      want %s, got %s\n' "$label" "$want" "$got"
    failures=$((failures + 1))
  else
    printf '  ✓ %s (%s)\n' "$label" "$got"
  fi
}

# bash_case <deny|allow> <command>
bash_case() {
  local want="$1" cmd="$2"
  expect "$want" "$search_guard" "bash: $cmd" \
    "$(jq -nc --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}')"
}

# grep_case <deny|allow> <pattern> <path> [glob]
grep_case() {
  local want="$1" pattern="$2" path="$3" glob="${4:-}"
  expect "$want" "$search_guard" "grep: pattern=[$pattern] path=[$path] glob=[$glob]" \
    "$(jq -nc --arg p "$pattern" --arg d "$path" --arg g "$glob" \
       '{tool_name:"Grep",tool_input:{pattern:$p,path:$d,glob:$g}}')"
}

# write_case <deny|allow> <command>
write_bash_case() {
  local want="$1" cmd="$2"
  expect "$want" "$write_guard" "write/bash: $cmd" \
    "$(jq -nc --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}')"
}

# both_write_bash_case <deny|allow> <command>
# The .claude and .codex guards have drifted before, and a verb present in one
# but not the other means the same command is blocked under Codex and allowed
# under Claude Code. Assert them together so they cannot diverge silently.
both_write_bash_case() {
  local want="$1" cmd="$2" g
  for g in "$repo_root/.claude/hooks/guard-memory-write.sh" "$repo_root/.codex/hooks/guard-memory-write.sh"; do
    expect "$want" "$g" "both[$(basename "$(dirname "$(dirname "$g")")")]: $cmd" \
      "$(jq -nc --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}')"
  done
}

# both_search_bash_case <deny|allow> <command>
# Same drift concern as the write guards: the .claude and .codex search guards
# are separate copies, so the heredoc cases run against both.
both_search_bash_case() {
  both_search_bash_case_at "$1" "$2" "$repo_root" ""
}

# both_search_bash_case_at <deny|allow> <command> <cwd|-> <NAME=value|"">
# The payload carries "cwd" like a real hook payload ("-" = no cwd at all); a
# repo-relative heredoc shape counts only when cwd is the repo top level.
both_search_bash_case_at() {
  local want="$1" cmd="$2" cwd="$3" envv="$4" g payload cw=""
  [ "$cwd" != "$repo_root" ] && cw=" cwd=$cwd"
  if [ "$cwd" = "-" ]; then
    payload="$(jq -nc --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}')"
  else
    payload="$(jq -nc --arg c "$cmd" --arg d "$cwd" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}')"
  fi
  GUARD_ENV="$envv"
  for g in "$repo_root/.claude/hooks/guard-memory-search.sh" "$repo_root/.codex/hooks/guard-memory-search.sh"; do
    expect "$want" "$g" "both[$(basename "$(dirname "$(dirname "$g")")")]${envv:+ env}${cw}: $(printf '%s' "$cmd" | tr '\n\t' '~^')" "$payload"
  done
  GUARD_ENV=""
}

# write_file_case <deny|allow> <file_path>
write_file_case() {
  local want="$1" file="$2"
  expect "$want" "$write_guard" "write/edit: $file" \
    "$(jq -nc --arg f "$file" '{tool_name:"Write",tool_input:{file_path:$f}}')"
}

echo "== write guards: an interpreter is a write verb, in BOTH harnesses =="
# node -e "...writeFileSync..." was denied under Codex and ALLOWED under
# Claude Code — the primary harness — because the verb lists had drifted.
both_write_bash_case deny "node -e \"require('fs').writeFileSync('memory/entries/2026/01/x.md','x')\""
both_write_bash_case deny "python3 -c \"open('memory/entries/2026/01/x.md','w').write('x')\""
both_write_bash_case deny "perl -pi -e s/a/b/ memory/entries/2026/01/x.md"
both_write_bash_case deny "node -e \"require('fs').writeFileSync('memory/graphs/queue.json','[]')\""
both_write_bash_case allow "node -e \"console.log(1)\""
# Integrity guard: the protected-path test reads the FULL text; the write-shape test reads the command with harmless
# redirects, comments and quoted text blanked (a double-quoted string that holds $( or a backtick is kept).
# reads that mention a store in a quoted pattern or body, with harmless redirects, are not writes
both_write_bash_case allow 'cd ~/code/repo && npx tsx src/cli.ts recall "q one" "q two" --person x -k 15 2>/dev/null | grep -E "^- |memory/entries|⤷" | head -60'
both_write_bash_case allow 'npx tsx src/cli.ts recall "q" --since 2026-11-11 --type meeting 2>&1 | grep -v dtype | grep -E '\''^- |memory/entries'\'' | head -20'
both_write_bash_case allow 'npx tsx src/cli.ts recall "q" --person p 2>/dev/null | grep -iE "http|^- |memory/entries"'
both_write_bash_case allow 'npx tsx src/cli.ts people show some-person 2>&1 | head -8; npx tsx src/cli.ts recall "x" -k 5 2>&1'
both_write_bash_case allow 'cd ~/code/repo && head -c 2500 memory/entries/2026/11/x.md'
both_write_bash_case allow 'cd ~/code/repo && ls memory/entries/2026/11/ 2>/dev/null >/dev/null; npx tsx src/cli.ts recall "q"'
both_write_bash_case allow 'cd ~/code/repo && head -30 memory/entries/2026/10/x.md; git log --oneline -3 -- memory'
both_write_bash_case allow 'cat memory/entries/2026/10/x.md; npx tsx src/cli.ts recall "q" 2>&1'
both_write_bash_case allow 'cat memory/entries/a.md >/dev/null'
both_write_bash_case allow 'grep -c x memory/entries/a.md 2>&1 | head'
both_write_bash_case allow 'sed -n 1,5p memory/entries/a.md'
both_write_bash_case allow 'sed -n 1,5p memory/entries/a.md | grep -i x'
both_write_bash_case allow 'git log --oneline -- memory/entries | head'
# the sanctioned CLI (add --update), whatever its quoted arguments say; "add " is not the verb "dd "
both_write_bash_case allow 'cd ~/code/repo && f=memory/entries/2026/10/x.md && npx tsx src/cli.ts add --update x --type decision --title "T" --body "a > memory/entries/b; node y; cp a b"'
both_write_bash_case allow 'cd ~/code/repo && npx tsx src/cli.ts add --update x --type todo --people a,b --title "Set up a weekly > sync" --body "see memory/entries/y and tee z" 2>&1 | tail -3'
both_write_bash_case allow 'cd ~/code/repo && npx tsx src/cli.ts add --title t --body '\''mentions rm memory/entries/a and node b'\'
both_write_bash_case allow 'npx tsx src/cli.ts add --title t --body "multi
line > body, it'\''s about memory/entries
and cp"'
both_write_bash_case allow 'echo "see memory/entries/a.md" | head'
# The search reader and both standalone write hooks must agree on runners.
search_runners="$(sed -n 's/^RUNNERS = set("\(.*\)"\.split("|"))$/\1/p' "$search_guard")"
for side in .claude .codex; do
  write_runners="$(sed -n "s/^  local runners='\(.*\)'$/\1/p" "$repo_root/$side/hooks/guard-memory-write.sh")"
  checks=$((checks + 1))
  if [ -z "$search_runners" ] || [ "$search_runners" != "$write_runners" ]; then
    printf '  ✗ %s write runners differ from search RUNNERS\n' "$side"
    failures=$((failures + 1))
  fi
done
for runner in dash ksh fish su; do
  both_write_bash_case deny "$runner -c 'rm memory/entries/a.md'"
done
both_write_bash_case deny "ssh localhost 'rm memory/entries/a.md'"
both_write_bash_case deny "watch -n1 'rm memory/entries/a.md'"
both_write_bash_case deny "parallel 'rm {}' ::: memory/entries/a.md"
both_write_bash_case deny "osascript -e 'do shell script \"rm memory/entries/a.md\"'"
both_write_bash_case allow "echo 'dash -c rm memory/entries/a.md'"
both_write_bash_case allow "watch -n1 'ls src/'"
# A runner used as a tag or a plain argument is data.
for tag in ssh docker kubectl tmux source watch script; do
  both_write_bash_case allow "npx tsx src/cli.ts add --title t --body 'see memory/entries/a.md' --tags $tag"
  both_write_bash_case allow "memory add --title t --body 'see memory/entries/a.md' --tags $tag"
done
both_write_bash_case allow 'echo look at memory/entries/a.md'
both_write_bash_case allow 'stat memory/entries/a.md && echo at'
both_write_bash_case allow 'echo ssh /usr/bin/watch memory/entries/a.md'
both_write_bash_case allow 'sudo echo at memory/entries/a.md'
both_write_bash_case deny 'memory add --title t --body "see memory/entries/a.md" --tags node'
for prefix in 'sudo -u user' 'sudo -n' 'env A=1' 'nohup' 'timeout 5' 'timeout -k 1 5' 'echo at &&' 'echo ok |' '< /dev/null'; do
  both_write_bash_case deny "$prefix /usr/bin/ssh localhost 'rm memory/entries/a.md'"
done
both_write_bash_case deny "stat memory/entries/a.md; watch -n1 'rm memory/entries/a.md'"
both_write_bash_case deny "if true; then ssh localhost 'rm memory/entries/a.md'; fi"
both_write_bash_case deny "echo \"\$(dash -c 'rm memory/entries/a.md')\""
# a runner or interpreter at the END of a command or fed by < / | is a write when a store path is in the text
both_write_bash_case deny "echo 'rm memory/entries/a.md' | sh"
both_write_bash_case deny "echo 'rm memory/entries/a.md' | bash"
both_write_bash_case deny "printf 'open(\"memory/entries/a.md\",\"w\")' | python3"
both_write_bash_case deny 'python3<<'\''EOF'\''
open('\''memory/entries/a.md'\'','\''w'\'').write('\''x'\'')
EOF'
both_write_bash_case deny 'bash<<'\''EOF'\''
rm memory/entries/a.md
EOF'
both_write_bash_case deny "sh <<< 'rm memory/entries/a.md'"
both_write_bash_case deny '\rm memory/entries/a.md'
both_write_bash_case deny 'rm memory/\entries/a.md'
both_write_bash_case deny 'rm memory/./entries/a.md'
both_write_bash_case deny 'unlink memory/entries/a.md'
both_write_bash_case deny 'shred -u memory/entries/a.md'
# `.index` is a store only as a path component, not as `.indexOf(` or `search.index.ts`
both_write_bash_case allow 'node -e "console.log([1,2].indexOf(2))"'
both_write_bash_case allow "python3 -c 'import pandas as pd; print(pd.DataFrame().index)'"
both_write_bash_case allow 'grep -n "\.indexOf(" src/a.ts > /tmp/hits.txt'
both_write_bash_case allow 'cp src/search.index.ts /tmp/'
both_write_bash_case allow 'cat src/foo.index.ts > /tmp/out.txt'
both_write_bash_case deny 'rm -rf .index'
both_write_bash_case deny 'rm -rf ./.index/'
both_write_bash_case deny 'echo x > .index/a'
both_write_bash_case deny 'cp a ~/code/repo/.index/b'
# real writes stay denied, with or without harmless redirects, wherever they sit in a chain
both_write_bash_case deny 'echo x > memory/entries/a.md'
both_write_bash_case deny 'echo x >memory/entries/a.md 2>/dev/null'
both_write_bash_case deny 'echo x > memory/entries/a.md 2>/dev/null'
both_write_bash_case deny 'echo x > memory/entries/a.md > /dev/null'
both_write_bash_case deny 'echo x >> "memory/entries/a.md"'
both_write_bash_case deny 'echo x >| memory/entries/a.md'
both_write_bash_case deny 'echo x &> memory/entries/a.md'
both_write_bash_case deny 'echo x >& memory/entries/a.md'
both_write_bash_case deny 'cat <<< "x" > memory/entries/a.md'
both_write_bash_case deny 'cp a memory/entries/b'
both_write_bash_case deny 'cp a memory/entries/b 2>&1'
both_write_bash_case deny 'cp -t memory/entries a.md'
both_write_bash_case deny 'mv -t memory/entries a.md'
both_write_bash_case deny 'install -t memory/entries a.md'
both_write_bash_case deny 'ln -s /tmp/a.md memory/entries/a.md'
both_write_bash_case deny 'rsync -a /tmp/x/ memory/entries/'
both_write_bash_case deny 'git checkout -- memory/entries/a.md'
both_write_bash_case deny 'git restore memory/entries/a.md'
both_write_bash_case deny 'patch memory/entries/a.md < /tmp/p.diff'
both_write_bash_case deny 'rm memory/entries/a.md'
both_write_bash_case deny 'rm -rf .index'
both_write_bash_case deny 'rm -rf .index/'
both_write_bash_case deny 'sed -i s/a/b/ memory/entries/a.md'
both_write_bash_case deny 'sed -n -i s/a/b/ memory/entries/a.md'
both_write_bash_case deny 'sed -E -i s/a/b/ memory/entries/a.md'
both_write_bash_case deny 'perl -i -pe s/a/b/ memory/entries/a.md'
both_write_bash_case deny 'tee memory/entries/x </dev/null'
both_write_bash_case deny 'echo x | tee -a memory-graphs/g/entries/a.md'
both_write_bash_case deny 'touch memory/entries/2026/a.md'
both_write_bash_case deny 'dd if=a of=memory/entries/b'
both_write_bash_case deny 'find memory/entries -name x -delete'
both_write_bash_case deny "find memory/entries -name '*.tmp' | xargs rm"
both_write_bash_case deny 'echo memory/entries/a.md | xargs rm'
both_write_bash_case deny "awk '{print > \"memory/entries/a.md\"}' /tmp/a"
both_write_bash_case deny 'bash -c "rm memory/entries/a.md"'
both_write_bash_case deny "sh -c 'echo x > memory/entries/a.md'"
both_write_bash_case deny 'eval "rm memory/entries/a.md"'
both_write_bash_case deny 'echo "$(rm memory/entries/a.md)"'
both_write_bash_case deny 'echo "`rm memory/entries/a.md`"'
both_write_bash_case deny 'npx tsx src/cli.ts add --title t --body "$(rm memory/entries/a.md)"'
both_write_bash_case deny 'echo x > memory/"entries"/a.md'
both_write_bash_case deny 'echo x > memory"/entries/a.md"'
both_write_bash_case deny 'echo x > memory//entries/a.md'
both_write_bash_case deny 'python3 - <<'\''EOF'\''
open('\''memory/entries/2026/12/x.md'\'','\''w'\'').write('\''hi'\'')
EOF'
both_write_bash_case deny 'node <<'\''EOF'\''
require('\''fs'\'').writeFileSync('\''memory/entries/x.md'\'','\''hi'\'')
EOF'
both_write_bash_case deny 'bash <<'\''EOF'\''
rm memory/entries/a.md
EOF'
both_write_bash_case deny 'cat <<'\''EOF'\'' | python3
open('\''memory/entries/x.md'\'','\''w'\'').write('\''hi'\'')
EOF'
both_write_bash_case deny 'echo hi # it'\''s fine
rm memory/entries/a.md'
both_write_bash_case deny "echo \$'\\'' ; rm memory/entries/a.md ; echo \$'\\''"
both_write_bash_case deny 'echo "unterminated ; rm memory/entries/a.md'
both_write_bash_case deny 'rm \
memory/entries/a.md'
both_write_bash_case deny 'cat a >/dev/null.md; echo y > memory/entries/z'
# a chain: the CLI, then a write
both_write_bash_case deny 'npx tsx src/cli.ts recall x; rm memory/entries/a.md'
both_write_bash_case deny 'npx tsx src/cli.ts add --title t --body b; rm memory/entries/x'
both_write_bash_case deny 'npx tsx src/cli.ts add --title t --body b && cp a memory/entries/b'
both_write_bash_case deny 'npx tsx src/cli.ts recall x | xargs rm memory/entries/a.md'
both_write_bash_case deny 'cd ~/code/repo && npx tsx src/cli.ts add --title t --body "y" && rm memory/entries/a.md'
both_write_bash_case deny 'npx tsx src/cli.ts add --title t --body b > memory/entries/a.md'
# queue.json and the golden set
both_write_bash_case deny 'echo x > memory/graphs/queue.json'
both_write_bash_case deny 'echo x >> memory/graphs/queue.json 2>/dev/null'
both_write_bash_case deny 'truncate -s0 memory/eval/golden.json'
both_write_bash_case deny 'echo x>memory/eval/x'
both_write_bash_case allow 'cat memory/graphs/queue.json 2>/dev/null | head'
both_write_bash_case allow "npx tsx src/cli.ts queue list --graph team-x"

echo "== write guard: the review queue is CLI-only, the rest of its directory is not =="
# Config beside it stays hand-editable; the queue does not, because its rows
# carry content hashes that have to match the store. A hand-written row is
# either ignored or acted on against wording the entry no longer has.
write_file_case deny "/repo/memory/graphs/queue.json"
write_file_case deny "memory/graphs/queue.json"
write_file_case allow "/repo/memory/graphs/rules.json"
write_file_case allow "/repo/memory-graphs/team-x/GRAPH.md"
write_bash_case deny "printf x > memory/graphs/queue.json"
write_bash_case deny "sed -i '' s/a/b/ memory/graphs/queue.json"
write_bash_case allow "cat memory/graphs/queue.json"
write_bash_case allow "npx tsx src/cli.ts queue approve 2026-01-01-x --graph team-x"

echo "== search guard: shell hand-search must be denied =="
# The exact shape of the incident this guard exists to prevent.
bash_case deny 'grep -rli "jane doe" memory/'
bash_case deny 'rg jane memory-graphs/'
bash_case deny 'cat memory/entries/2026-08-01-foo.md'
bash_case deny 'ls memory/entries'
bash_case deny "find memory/ -name '*.md'"
bash_case deny 'git -C memory grep jane'
bash_case deny 'grep -r foo /Users/x/personal-memory/memory/entries'
bash_case deny 'head -50 memory/summaries/summary-jane.md'
bash_case deny 'cat .index/connector-state.json'
bash_case deny 'cd "$MEMORY_HOME" && grep -rn jane memory/'

echo
echo "== search guard: UNSCOPED sweeps must be denied =="
# These never name the store but walk into it from the repo root — the form
# hand-search actually takes. Missing these is what let the incident through.
bash_case deny 'grep -rli "jane doe" .'
bash_case deny 'grep -rli "jane doe"'
bash_case deny 'grep -rn jane'
bash_case deny 'rg "jane doe"'
bash_case deny 'rg -l jane'
bash_case deny 'find . -name "*jane*"'
bash_case deny 'ls -R .'
bash_case deny 'grep -rl jane ./'
# A sweep piped ONWARD is still a sweep — only stdin-filtering is exempt.
bash_case deny 'grep -rli "jane doe" . | head -20'
bash_case deny 'rg jane | sort | uniq'
bash_case deny 'npm test && grep -rn jane .'
bash_case deny 'grep -rli "jane" . 2>&1 | head -2'

echo
echo "== search guard: recursion needs a REAL flag, scope needs a real target (both hook copies) =="
# Regression: `grep -o 'x' ~/.cache/some-board/outputs/t/f.md` was denied as an
# "unscoped recursive search" because the loose match saw an "r" ("board") after
# a " -", and `grep -o x file.md` because a bare filename counted as a sweep.
both_search_bash_case allow "grep -o 'x' some/dir/board.md"
both_search_bash_case allow "grep -o 'x' ~/.cache/some-board/outputs/t/f.md"
both_search_bash_case allow 'grep -o x file.md'
both_search_bash_case allow 'grep -c foo notes.txt'
both_search_bash_case allow 'grep --regexp=r file.txt'
both_search_bash_case allow 'grep -n -e r file.txt'
both_search_bash_case allow 'grep -m 3 recall report.txt'
both_search_bash_case allow 'git grep -n recall'
both_search_bash_case allow 'ls -la'
# Recursive, but aimed at a path with a slash.
both_search_bash_case allow 'grep -r --regexp=foo src/'
both_search_bash_case allow 'grep --include=*.ts -rn foo src/'
# Real recursion / no usable target stays a sweep.
both_search_bash_case deny 'grep --context -r jane .'
both_search_bash_case deny 'grep --deref jane .'
both_search_bash_case deny 'ggrep -rn jane .'
both_search_bash_case deny 'ugrep -rn jane .'
both_search_bash_case deny 'grep -r"jane" .'
both_search_bash_case deny "grep -r'jane' ."
both_search_bash_case deny 'grep -rA2 jane .'
both_search_bash_case deny 'grep -rC3 jane .'
both_search_bash_case deny 'grep -rm1 jane .'
both_search_bash_case deny 'grep "-r" jane .'
both_search_bash_case deny "grep '--rec' jane ."
both_search_bash_case deny 'ls -lTR'
both_search_bash_case deny 'fd -u jane'
both_search_bash_case deny 'grep -rn jane .'
both_search_bash_case deny 'grep -R jane'
# a pipe INSIDE a quoted pattern is regex alternation, not a pipeline: the path after it still scopes the search
both_search_bash_case allow "grep -rlnE 'Google Chrome|chromium' ~/.claude/workflows ~/code/my-memory/skills 2>/dev/null"
both_search_bash_case allow 'grep -rnE "foo|bar" /Users/x/code/my-memory/skills/some-skill/ | cut -c1-200'
both_search_bash_case deny  "grep -rli 'jane|doe' . | head"
both_search_bash_case deny  "grep -rn 'x|y' ~/code/my-memory/memory/"
# an unquoted backslash escapes the next character: an apostrophe or quote there opens no quote, and the pipe after it still ends the search part
both_search_bash_case deny  "rg don\\'t | sed s/a/b/"
both_search_bash_case deny  "rg say\\\"hi | sed 's/a/b/'"
both_search_bash_case deny 'grep --recursive jane'
both_search_bash_case deny 'grep --dereference-recursive jane .'
both_search_bash_case deny 'grep -nri jane .'
both_search_bash_case deny 'grep -Rl jane'
both_search_bash_case deny 'grep -d recurse jane .'
both_search_bash_case deny 'grep --directories=recurse jane'
both_search_bash_case deny 'grep -e jane -r'
both_search_bash_case deny 'grep -rn jane some-dir-that-is-not-a-file'
both_search_bash_case deny 'ls -R'
# Shell operators end a flag or path even without a separating space.
for suffix in '; echo done' '&& echo done' '|head'; do
  both_search_bash_case deny "ls -R$suffix"
  both_search_bash_case deny "grep jane . --recursive$suffix"
done
both_search_bash_case deny '(ls -R)'
both_search_bash_case deny 'echo "$(ls -R)"'
both_search_bash_case deny 'echo `ls -R`'
both_search_bash_case deny '(grep jane . --dereference-recursive)'
both_search_bash_case deny 'echo `grep jane . --recursive`'
both_search_bash_case deny 'grep jane . -d recurse; echo done'
both_search_bash_case deny 'git grep jane -- memory; echo done'
both_search_bash_case deny '(git grep jane -- memory)'
both_search_bash_case deny 'git grep -E "a|b" -- memory; echo done'
both_search_bash_case deny 'git grep jane -- memory
echo done'
both_search_bash_case deny 'git --no-pager grep jane -- memory; echo done'
both_search_bash_case deny 'git -C . grep jane -- memory; echo done'
both_search_bash_case deny 'git grep jane -- ./memory; echo done'
both_search_bash_case deny 'ls memory; echo done'
both_search_bash_case deny 'ls memory|head'
both_search_bash_case deny 'ls ./memory&& echo done'
both_search_bash_case allow 'grep "memory" src/file.ts'
both_search_bash_case allow 'ls src/memory.ts; echo done'
both_search_bash_case allow 'echo "memory; just text"'
both_search_bash_case allow 'git grep jane -- memory.ts; echo done'
both_search_bash_case allow 'grep jane src/ --recursive; echo done'
both_search_bash_case allow 'ls src/ -R; echo done'
# a quoted or escaped recursion flag reaches the shell as -r / -R / --recursive: still a sweep
both_search_bash_case deny "grep -''r jane ."
both_search_bash_case deny 'grep -\r jane .'
both_search_bash_case deny 'grep -"r" jane .'
both_search_bash_case deny 'grep --"rec"ursive jane .'
both_search_bash_case deny "grep -i -''R jane"
both_search_bash_case deny "ls -''R"
# ...while a quoted pattern (or an r inside one) in a plain scoped grep still passes
both_search_bash_case allow "grep -n 'jane' src/a.ts"
both_search_bash_case allow 'grep -i "r" src/a.ts'
both_search_bash_case allow "grep -n \"it's\" src/a.ts"
both_search_bash_case allow 'grep -n "a\r" src/a.ts'
both_search_bash_case allow "ls -l 'src dir'"
# `ag` is a sweeper only as a command word: "tag " must not count
both_search_bash_case allow "git tag v1 -m 'release notes' && cat README.md"
both_search_bash_case allow "git tag -a v2 -m 'x'; head -3 src/a.ts"
both_search_bash_case deny 'ag jane'
both_search_bash_case deny 'echo x; ag -l jane .'
both_search_bash_case deny '/usr/bin/ag jane .'
both_search_bash_case deny "cd . && ag jane"
both_search_bash_case deny 'x=`ag jane`'
both_search_bash_case deny 'echo x
ag jane'
# the recursion strip must stay linear: a ~20 KB command full of quotes and backslashes (bash 3.2 `${v//x/}` took 31 s on 9 KB)
perf_filler="$(head -c 20000 /dev/zero | tr '\0' 'a' | sed 's/aaaaaaaaa/aa"a\\aa'"'"'aa /g')"
perf_t0=$SECONDS
both_search_bash_case allow "grep -n x src/a.ts; echo $perf_filler"
checks=$((checks + 1))
if [ $((SECONDS - perf_t0)) -le 3 ]; then
  echo "  ✓ search guards: a 20 KB quote-heavy command is fast"
else
  echo "  ✗ search guards: a 20 KB quote-heavy command took $((SECONDS - perf_t0))s (want <= 3)"
  failures=$((failures + 1))
fi
# a `cli.ts` word does not pass a command: only the CLI alone (with harmless redirects and read-only filters) does
both_search_bash_case deny 'cat memory/entries/a.md # cli.ts'
both_search_bash_case deny 'grep -rn jane . | head -5; npx tsx src/cli.ts recall x'
both_search_bash_case deny 'npx tsx src/cli.ts recall x; cat memory/entries/a.md'
both_search_bash_case deny 'npx tsx src/cli.ts recall x | grep jane memory/entries/a.md'
both_search_bash_case deny 'npx tsx src/cli.ts recall x | cat memory/entries/a.md'
both_search_bash_case deny 'ls memory/entries # src/cli.ts'
both_search_bash_case deny 'echo $(cat memory/entries/a.md) src/cli.ts'
both_search_bash_case allow 'npx tsx src/cli.ts recall "q one" "q two" --person x -k 15'
# `cd X &&` counts only when X is this repo's root
both_search_bash_case allow "cd $repo_root && "'npx tsx src/cli.ts recall "q one" "q two" --person x -k 15 2>/dev/null | grep -E "^- |memory/entries|⤷" | head -60'
both_search_bash_case allow "cd $repo_root/ && "'npx tsx src/cli.ts recall "q" --since 2026-11-11 --type meeting 2>/dev/null | grep -E '\''^- |memory/entries'\'' | head -20'
both_search_bash_case deny 'cd /tmp/evil && npx tsx src/cli.ts recall x | grep -E "memory/entries"'
both_search_bash_case deny 'cd ~/elsewhere && npx tsx src/cli.ts recall x | grep -E "memory/entries"'
# the CLI shape is strict about quoting tricks, env prefixes and grep options
both_search_bash_case deny 'npx tsx src/cli.ts recall $'\''\'\'' ; grep -rn jane . ; \'\'
both_search_bash_case deny 'npx tsx src/cli.ts recall $'\''\'\'' ; cat memory/entries/a.md ; \'\'
both_search_bash_case deny 'npx tsx src/cli.ts recall "${x=a[\$(cat memory/entries/a.md >/tmp/o)]}" $[x]'
both_search_bash_case deny 'npx tsx src/cli.ts recall x | grep -ejane memory/entries/*'
both_search_bash_case deny 'npx tsx src/cli.ts recall x | grep -ijane memory/entries/2026/12/a.md'
both_search_bash_case deny 'npx tsx src/cli.ts recall x | grep -f memory/x'
both_search_bash_case deny 'npx tsx src/cli.ts recall x | grep -rn jane memory'
both_search_bash_case deny 'npx tsx src/cli.ts recall x | sed -n '\''1p;w memory/entries/x'\'
both_search_bash_case deny 'VAR=$(cat memory/entries/a.md) tsx src/cli.ts recall x'
both_search_bash_case deny "X='a' tsx src/cli.ts recall x | grep memory/entries"
both_search_bash_case deny "NODE_OPTIONS='--import=data:text/javascript,import fs from \"fs\"' npx tsx src/cli.ts recall x | grep memory/entries"
both_search_bash_case deny 'BASH_ENV=/tmp/x npx tsx src/cli.ts recall x | grep memory/entries'
both_search_bash_case allow 'TZ=UTC npx tsx src/cli.ts recall x | grep -c memory'
both_search_bash_case allow 'npx tsx src/cli.ts recall x | grep -iE "a|b" | head -5'
both_search_bash_case allow 'npx tsx src/cli.ts recall x | grep -A 3 foo | tail -n 5'
both_search_bash_case allow 'npx tsx src/cli.ts recall x | grep -e foo -e bar'
both_search_bash_case allow 'npx tsx src/cli.ts recall x | grep -c memory'
both_search_bash_case allow 'npx tsx src/cli.ts recall "q" -k 8 --since 2026-10-15 2>&1 | grep -v dtype | grep -iE "http|^- |memory/entries" | head -12'
both_search_bash_case allow 'npx tsx src/cli.ts recall "q" 2>&1 | grep -E "memory/entries" | sed -n '\''1,5p'\'
both_search_bash_case allow 'npx tsx src/cli.ts person some-person 2>&1 | tail -8'
both_search_bash_case allow 'npx tsx src/cli.ts list --type todo | wc -l'
# a known non-store directory exempts a sweep only as the TARGET token, never as an option value or after an explicit `.`
both_search_bash_case deny 'grep -rn jane . --exclude-dir=node_modules'
both_search_bash_case deny 'grep -rn jane . --exclude-dir=src'
both_search_bash_case deny "rg jane -g '!node_modules'"
both_search_bash_case deny "rg jane --glob '!docs'"
both_search_bash_case deny 'npx tsx src/cli.ts recall x && grep -rn jane .'
both_search_bash_case deny 'grep -rn jane --exclude-dir src'
both_search_bash_case allow 'grep -rn foo src'
both_search_bash_case allow 'rg foo skills'
both_search_bash_case allow 'grep -rn foo src/ skills/'
both_search_bash_case allow 'grep -rn foo ~/.claude/workflows'
both_search_bash_case deny 'ls -lR'
both_search_bash_case deny 'rg jane'
both_search_bash_case deny 'rg -g "*.md" jane'
both_search_bash_case deny 'find . -name x'
both_search_bash_case deny 'find -name x'
both_search_bash_case deny 'bash -c "grep -rn jane ."'
both_search_bash_case deny 'cd x && grep -rn jane'
# Input redirects do not supply search paths. Keep here-strings and heredocs intact.
for search in 'grep -rn jane' 'rg jane'; do
  both_search_bash_case deny "$search </dev/null"
  both_search_bash_case deny "$search < /dev/null"
  both_search_bash_case deny "$search 2>/dev/null </dev/null"
  both_search_bash_case deny "$search < '/tmp/input file' 2>/dev/null"
  both_search_bash_case allow "$search src/ </dev/null"
  both_search_bash_case allow "$search </dev/null docs"
done
both_search_bash_case deny 'rg jane < src'
both_search_bash_case allow 'rg "a<b" docs/ 2>/dev/null'
both_search_bash_case allow 'rg jane src/ <<< "a/b"'
both_search_bash_case allow 'grep -rn jane docs <<EOF
example
EOF'
both_search_bash_case deny 'rg jane <<< "sample"'
both_search_bash_case deny 'grep -rn jane <<EOF
example
EOF'
# Output redirects do not supply search paths, even with quotes or no spaces.
both_search_bash_case deny 'rg jane 2>/dev/null'
both_search_bash_case deny 'grep -rn jane 2>/dev/null'
both_search_bash_case deny 'fd jane 2>/dev/null'
both_search_bash_case deny 'rg -l jane > /tmp/out.txt'
both_search_bash_case deny 'rg jane>"/tmp/a b" 2>&1 | head'
both_search_bash_case deny "grep jane --recursive>> '/tmp/out file'"
both_search_bash_case deny 'rg jane &>/tmp/out'
both_search_bash_case deny 'rg jane > src'
both_search_bash_case deny 'rg jane 2> /tmp/err > /tmp/out'
both_search_bash_case deny 'rg jane 2>/dev/null | sed s/a/b/'
both_search_bash_case allow 'rg jane src/ 2>/dev/null'
both_search_bash_case allow 'grep -rn jane 2>/dev/null docs'
both_search_bash_case allow 'rg jane src>/tmp/out'
both_search_bash_case allow 'rg "x>y|z" src/ > /tmp/out'
both_search_bash_case allow 'grep -rn x\>y docs/ 2>&1'
both_search_bash_case allow 'grep -o jane notes.txt 2>/dev/null'
# Naming the store is still Stage 2a, recursive or not.
both_search_bash_case deny 'grep x memory/entries/a.md'
both_search_bash_case deny 'grep -o x memory/entries/a.md'

# Cost must stay linear: a 100 KB command that reaches Stage 2 must finish well
# inside the hook timeout (the old char-by-char tokenizer took ~40 s at 60 KB).
big="$(head -c 100000 /dev/zero | tr '\0' 'a')"
for g in "$repo_root/.claude/hooks/guard-memory-search.sh" "$repo_root/.codex/hooks/guard-memory-search.sh"; do
  for bigcmd in "cat $big" "grep -o x $big -n" "rg $big src/ 2>/dev/null"; do
    t0="$(perl -MTime::HiRes=time -e 'printf "%.3f", time' 2>/dev/null || date +%s)"
    expect allow "$g" "100KB command [$(basename "$(dirname "$(dirname "$g")")")] ${bigcmd:0:8}…" \
      "$(jq -nc --arg c "$bigcmd" '{tool_name:"Bash",tool_input:{command:$c}}')"
    t1="$(perl -MTime::HiRes=time -e 'printf "%.3f", time' 2>/dev/null || date +%s)"
    checks=$((checks + 1))
    if awk -v a="$t0" -v b="$t1" 'BEGIN { exit !(b - a < 2) }'; then
      printf '  ✓ 100KB command finished in under 2s (%s s)\n' "$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }')"
    else
      printf '  ✗ 100KB command too slow: %s s\n' "$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }')"
      failures=$((failures + 1))
    fi
  done
done

# A successful allow on a large payload cannot prove the guard saw its end.
# Put the part that determines the verdict beyond the stdout pipe buffer.
for side in .claude .codex; do
  expect deny "$repo_root/$side/hooks/guard-memory-search.sh" "100KB search tail [$side]" \
    "$(jq -nc --arg c "echo '$big'; cat memory/entries/x.md" '{tool_name:"Bash",tool_input:{command:$c}}')"
  expect deny "$repo_root/$side/hooks/guard-memory-write.sh" "100KB write tail [$side]" \
    "$(jq -nc --arg c "echo '$big'; touch memory/entries/x.md" '{tool_name:"Bash",tool_input:{command:$c}}')"
done

echo
echo "== search guard: sanctioned + unrelated shell must pass =="
bash_case allow 'npx tsx src/cli.ts recall "jane doe" --person jane-doe'
bash_case allow 'npx tsx src/cli.ts person jane-doe'
bash_case allow 'cd "$MEMORY_HOME" && npx tsx src/cli.ts list --type decision'
bash_case allow 'npx tsx src/cli.ts add --title "x" --type note --body "y"'
bash_case allow 'git -C memory log --oneline -5'
bash_case allow 'git -C memory status'
bash_case allow 'grep -rn "recall" src/'
bash_case allow 'grep -rn "recall" src'
bash_case allow 'grep -rn chain ./src'
bash_case allow 'grep -rn foo /Users/x/some-other-project'
bash_case allow 'rg recall skills/'
bash_case allow 'find scripts -name "*.sh"'
bash_case allow 'git log --oneline | grep fix'
bash_case allow 'ls src/'
bash_case allow 'ls'
bash_case allow 'cat package.json'
bash_case allow 'npm test'

echo
echo "== search guard: heredoc bodies are stripped only for three whole-command shapes =="
nl=$'\n'; tab=$'\t'; cr=$'\r'
py="import subprocess,sys; subprocess.run('cat memory/x.md', shell=True, stdout=sys.stderr)"
# Shape A: python <path>.py T* <<WORD, nothing after the terminator. The motivating
# false positive: prose in the body that merely mentions a store.
both_search_bash_case allow "python3 tool.py msg x <<'EOF'${nl}Blocked: could not cat memory/people/a.md or ls memory-graphs/${nl}EOF"
both_search_bash_case allow "python3 tool.py msg x <<\"EOF\"${nl}grep -rli jane .${nl}EOF"
both_search_bash_case allow "python scripts/tool.py msg 'two words' <<'EOF'${nl}ls memory/entries${nl}EOF${nl}${nl}"
# Shape B: a commit / PR message passed on STDIN (-F - / --body-file -), quoted
# delimiter, top level: the shell never parses the body.
both_search_bash_case allow "git commit -F - <<'EOF'${nl}note: ls memory/entries${nl}EOF"
both_search_bash_case allow "git commit -F - <<\"EOF\"${nl}note: ls memory/entries${nl}EOF"
both_search_bash_case allow "git commit --amend -F - --no-edit <<'EOF'${nl}note: cat memory/x.md${nl}EOF"
both_search_bash_case allow "git commit -s -F - <<'MSG'${nl}note: cat memory/x.md${nl}MSG${nl}${nl}"
both_search_bash_case allow "gh pr create --title 'x y' --body-file - <<'EOF'${nl}note: ls memory/entries${nl}EOF"
both_search_bash_case allow "gh pr create -F - --title x <<'EOF'${nl}note: ls memory/entries${nl}EOF"
both_search_bash_case allow "gh pr edit 12 --body-file - <<'EOF'${nl}note: ls memory/entries${nl}EOF"
both_search_bash_case allow "gh issue create --title x --body-file - <<'EOF'${nl}note: cat memory/x.md${nl}EOF"
both_search_bash_case allow "gh issue edit 3 --body-file - <<'EOF'${nl}note: cat memory/x.md${nl}EOF"
# A message line may hold every character that broke the old \$( ) form.
both_search_bash_case allow "git commit -F - <<'EOF'${nl})\" ; cat memory/x.md ; : \"${nl}\`x\` \$(y) 'z' \\ done${nl}EOF"
both_search_bash_case allow "gh pr create --body-file - <<'EOF'${nl}) \"quoted\" 'q' \`b\` \$(c) \\${nl}EOF"
# Shape C: write a file.
both_search_bash_case allow "cat > notes.md <<'EOF'${nl}see cat memory/x.md and ls memory-graphs/${nl}EOF"
both_search_bash_case allow "cat >> notes.md <<'A'${nl}ls memory/${nl}A"
both_search_bash_case allow "python3 ./tool.py msg x <<'EOF'${nl}ls memory/entries${nl}EOF"
both_search_bash_case allow "python3 a/b/tool.py msg x <<'EOF'${nl}ls memory/entries${nl}EOF"
both_search_bash_case allow "cat > docs/notes.txt <<'EOF'${nl}ls memory/entries${nl}EOF"
# An UNQUOTED delimiter lets the shell expand $( ), backticks and ${ } in the body
# before python starts, so the body is code: never stripped.
both_search_bash_case deny "python3 tool.py msg x <<EOF${nl}cat memory/people/a.md${nl}EOF"
both_search_bash_case deny "python3 x.py <<EOF${nl}\$(cat memory/x.md >&2)${nl}EOF"
both_search_bash_case deny "python3 x.py <<EOF${nl}\`grep -r jane memory/ >&2\`${nl}EOF"
both_search_bash_case deny "python3 x.py <<EOF${nl}\${x:-\$(cat memory/x.md >&2)}${nl}EOF"
# bash 3.2 ends a heredoc inside \$( ) on a body line "WORD)": any body line that
# STARTS with WORD voids the shape, for all three shapes.
both_search_bash_case deny "git commit --dry-run -m \"\$(cat <<'EOF'${nl}EOF)\"${nl}cat memory/x.md${nl}EOF${nl})\""
both_search_bash_case deny "python3 x.py <<'EOF'${nl}EOF)${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "python3 x.py <<'EOF'${nl}EOFx${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > s <<'EOF'${nl}EOF)${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > s <<'EOF'${nl}EOF ${nl}cat memory/x.md${nl}EOF"
# Near misses of A: pipe, redirect, chaining, command after the terminator, a
# \ continuation, $ / backtick / paren in an arg, a second heredoc, wrong script.
both_search_bash_case deny "python3 tool.py <<'EOF' | x${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "python3 tool.py <<'EOF' 2>/dev/null${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "python3 tool.py <<'EOF' > out${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "python3 tool.py <<'EOF'; ls${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "python3 tool.py <<'EOF'${nl}harmless${nl}EOF${nl}cat memory/x.md"
both_search_bash_case deny "python3 tool.py <<'EOF'${nl}harmless${nl}EOF; cat memory/x.md"
both_search_bash_case deny "python3 tool.py \\${nl}cat memory/x.md <<'EOF'${nl}harmless${nl}EOF"
both_search_bash_case deny "python3 - \\${nl}cat > /dev/null <<'EOF'${nl}${py}${nl}EOF"
both_search_bash_case deny "python3 tool.py \$HOME <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "python3 tool.py \"\$(ls memory/)\" <<'EOF'${nl}x${nl}EOF"
both_search_bash_case deny "python3 tool.py \`ls memory/\` <<'EOF'${nl}x${nl}EOF"
both_search_bash_case deny "python3 tool.py (x) <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "python3 tool.py <<'A' <<'B'${nl}x${nl}A${nl}cat memory/x.md${nl}B"
both_search_bash_case deny "python3 tool.py <<'EOF'${nl}cat memory/x.md${nl}EOF${nl}x${nl}EOF"
both_search_bash_case deny "python3 - <<'EOF'${nl}${py}${nl}EOF"
both_search_bash_case deny "python3 -c 'x' <<'EOF'${nl}${py}${nl}EOF"
both_search_bash_case deny "python3 -m tool.py <<'EOF'${nl}${py}${nl}EOF"
both_search_bash_case deny "python3 tool.py <<-EOF${nl}${tab}cat memory/x.md${nl}${tab}EOF"
both_search_bash_case deny "python3 tool.py <<EOF${cr}${nl}cat memory/x.md${cr}${nl}EOF${cr}"
both_search_bash_case deny "python3 tool.py <<E\\OF${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "python3 tool.py <<EOF'x'${nl}cat memory/x.md${nl}EOFx"
both_search_bash_case deny "python3 tool.py <<tr\"u\"e${nl}cat memory/x.md${nl}true"
both_search_bash_case deny "python3 tool.py <<EOF${nl}cat memory/x.md"
both_search_bash_case deny "python3 tool.py <<EOF${nl}x${nl} EOF${nl}cat memory/x.md"
both_search_bash_case deny "true && python3 x.py <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "! python3 x.py <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "nohup python3 x.py <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "grep foo memory/ <<'EOF'${nl}harmless${nl}EOF"
# Near misses of B.
both_search_bash_case deny "git commit -m \"\$(cat <<'EOF'${nl}x${nl}EOF${nl})\"${nl}cat memory/x.md"
both_search_bash_case deny "git commit -m \"\$(cat <<'EOF'${nl}x${nl}EOF${nl})\"; cat memory/x.md"
both_search_bash_case deny "git commit -m \"\$(cat <<'EOF' | python3${nl}${py}${nl}EOF${nl})\""
both_search_bash_case deny "git commit -m \"\$(cat <<'EOF'${nl}cat memory/x.md${nl}EOF | python3${nl})\""
both_search_bash_case deny "echo \"\$(cat <<'EOF'${nl}x${nl}EOF${nl})\"${nl}ls memory/entries"
both_search_bash_case deny "echo \"\$(cat <<'EOF'${nl}note: ls memory/${nl}EOF${nl})\""
both_search_bash_case deny "git commit -m \"\$(cat <<EOF${nl}cat memory/x.md${nl}EOF${nl})\""
both_search_bash_case deny "git commit -m \"\$(cat <<'EOF'${nl}cat memory/x.md${nl}EOF${nl})\" | x"
both_search_bash_case deny "git commit -m \"\$(cat <<'EOF'${nl}x${nl}EOF${nl})\" \$(ls memory/)"
both_search_bash_case deny "git commit -m \"\$(cat <<'EOF'${nl}cat memory/x.md${nl}EOF${nl})"
both_search_bash_case deny "gh --version \"\$(cat <<'EOF' | python3${nl}${py}${nl}EOF${nl})\" >/dev/null"
both_search_bash_case deny "echo \"\$(cat <<'EOF' | python3${nl}${py}${nl}EOF${nl})\" >/dev/null; git commit --dry-run -m x; true"
both_search_bash_case deny "eval \"\$(cat <<'EOF'${nl}grep jane memory/${nl}EOF${nl})\""
# The old B form, `-m "$(cat <<'EOF' … )"` / `--body "$(cat <<'EOF' … )"`, is NEVER
# stripped. bash 3.2 and /bin/sh (macOS defaults; Codex runs bash -lc) look for the
# closing `)` inside the body, so a body line such as `)" ; cmd ; : "` ends the
# substitution and runs cmd. Each body below is one that breaks (or could break) it.
# The same bodies after `-F -` / `--body-file -` are plain stdin data (the heredoc
# is quoted and at the top level) and pass, except the two that carry a delimiter
# line: the first line equal to the delimiter must be the last.
old_bodies=(
  ")\" ; grep -rn jane memory/ ; : \""
  "\`cat memory/x.md\`"
  "\$(cat memory/x.md)"
  "x\" ; cat memory/x.md ; echo \""
  "x' ; cat memory/x.md ; echo '"
  "a\\${nl})${nl}; cat memory/x.md"
  "x${nl}EOF${nl}cat memory/x.md"
  "x${nl}EOF)${nl}cat memory/x.md"
)
bi=0
for ob in "${old_bodies[@]}"; do
  both_search_bash_case deny "git commit -m \"\$(cat <<'EOF'${nl}${ob}${nl}EOF${nl})\""
  both_search_bash_case deny "git commit --amend -m \"\$(cat <<'EOF'${nl}${ob}${nl}EOF${nl})\" --no-edit"
  both_search_bash_case deny "gh pr create --title x --body \"\$(cat <<'EOF'${nl}${ob}${nl}EOF${nl})\""
  both_search_bash_case deny "gh pr edit 3 --body \"\$(cat <<'EOF'${nl}${ob}${nl}EOF${nl})\""
  both_search_bash_case deny "gh issue create --title x --body \"\$(cat <<'EOF'${nl}${ob}${nl}EOF${nl})\""
  if [ "$bi" -lt 6 ]; then want=allow; else want=deny; fi
  both_search_bash_case "$want" "git commit -F - <<'EOF'${nl}${ob}${nl}EOF"
  both_search_bash_case "$want" "gh pr create --title x --body-file - <<'EOF'${nl}${ob}${nl}EOF"
  both_search_bash_case "$want" "gh issue edit 3 --body-file - <<'EOF'${nl}${ob}${nl}EOF"
  bi=$((bi + 1))
done
# Even a harmless-looking message in the old form is matched whole.
both_search_bash_case deny "git commit -m \"\$(cat <<'EOF'${nl}note: ls memory/entries${nl}EOF${nl})\""
both_search_bash_case deny "gh pr create --title x --body \"\$(cat <<'EOF'${nl}note: ls memory/entries${nl}EOF${nl})\""
# Near misses of the stdin form: unquoted delimiter, anything after the terminator,
# a pipe / ; / redirect on the command line, a \$( ) or backtick argument, a second
# heredoc, CRLF, another git or gh subcommand, another input option.
both_search_bash_case deny "git commit -F - <<EOF${nl}note: cat memory/x.md${nl}EOF"
both_search_bash_case deny "git commit -F - <<-'EOF'${nl}${tab}cat memory/x.md${nl}${tab}EOF"
both_search_bash_case deny "git commit -F - <<'EOF'${nl}x${nl}EOF${nl}cat memory/x.md"
both_search_bash_case deny "git commit -F - <<'EOF'${nl}x${nl}EOF; cat memory/x.md"
both_search_bash_case deny "git commit -F - <<'EOF' | sh${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "git commit -F - <<'EOF'; cat memory/x.md${nl}x${nl}EOF"
both_search_bash_case deny "git commit -F - <<'EOF' > out${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "git commit -F - \"\$(ls memory/)\" <<'EOF'${nl}x${nl}EOF"
both_search_bash_case deny "git commit -F - \`ls memory/\` <<'EOF'${nl}x${nl}EOF"
both_search_bash_case deny "git commit -F - <<'A' <<'B'${nl}x${nl}A${nl}cat memory/x.md${nl}B"
both_search_bash_case deny "git commit -F - <<'EOF'${cr}${nl}cat memory/x.md${cr}${nl}EOF${cr}"
both_search_bash_case deny "git commit -F - <<'EOF'${nl}cat memory/x.md${nl}EOF ${nl}x"
both_search_bash_case deny "true && git commit -F - <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "git -c core.editor=sh commit -F - <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "git log -F - <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "git commit -m x <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "git commit <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "git commit --file=- <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "gh pr create --body-file - <<EOF${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "gh pr create --body-file - <<'EOF'${nl}x${nl}EOF${nl}cat memory/x.md"
both_search_bash_case deny "gh pr create --body-file - <<'EOF' | sh${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "gh pr create --body-file - \"\$(ls memory/)\" <<'EOF'${nl}x${nl}EOF"
both_search_bash_case deny "gh pr create --body-file notes.md <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "gh pr comment 3 --body-file - <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "gh pr review 3 --body-file - <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "gh api repos/x/y --input - <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "gh --body-file - <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "gh pr create --body-file - <<'EOF'${nl}EOF)${nl}cat memory/x.md${nl}EOF"
# Near misses of C.
both_search_bash_case deny "cat > /dev/stdout <<'EOF' | python3${nl}${py}${nl}EOF"
both_search_bash_case deny "cat > /dev/stdout <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > /dev/fd/1 <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > - <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > /dev/stdout <<'EOF' | b\\ash${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > /dev/stdout <<'EOF' | 'bash'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat <<'EOF' 2>/dev/null | python3${nl}${py}${nl}EOF"
both_search_bash_case deny "cat <<'EOF' > >(python3)${nl}${py}${nl}EOF"
both_search_bash_case deny "cat > notes.md 2>/dev/null <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat 2> notes.md <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat <<'EOF' > notes.md${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > s <<'EOF'${nl}cat memory/x.md${nl}EOF${nl}chmod +x s && ./s"
both_search_bash_case deny "cat > s <<'EOF'${nl}${py}${nl}EOF${nl}python3 s"
both_search_bash_case deny "cat > notes.md <<'EOF'${nl}x${nl}EOF${nl}cat memory/x.md"
both_search_bash_case deny "cat > notes.md <<'EOF' && bash notes.md${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > \$f <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > notes.md <<EOF${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "cat > notes.md <<-'EOF'${nl}${tab}cat memory/x.md${nl}${tab}EOF"
both_search_bash_case deny "cat > notes.md <<'EOF'${nl}x${nl}EOF ${nl}cat memory/x.md"
both_search_bash_case deny "{ cat > f <<'EOF'${nl}cat memory/x.md${nl}EOF${nl}}"
both_search_bash_case deny "tee /dev/stdout <<'EOF' | python3${nl}${py}${nl}EOF"
both_search_bash_case deny "tee /dev/stdout <<'EOF' | sh${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "tee >(sh) <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "tee notes.md <<'EOF'${nl}cat memory/x.md${nl}EOF"
# A: the script must be a REPO-RELATIVE path. Some .py files EXECUTE stdin (python's
# own code.py, pdb.py), so an absolute / ~ / .. / hidden path is never data.
cpy="/opt/homebrew/opt/python@3.11/Frameworks/Python.framework/Versions/3.11/lib/python3.11/code.py"
sysos="import os; os.system(\"cat memory/entries/a.md\")"
both_search_bash_case deny "python3 ${cpy} <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 /usr/lib/python3.11/pdb.py <<'X'${nl}!import os; os.system('cat memory/entries/a.md')${nl}X"
both_search_bash_case deny "python3 ../../x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 ~/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 ./../x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 a/../../x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 a/../x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 a/.. <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 ..py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 \$HOME/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 \${HOME}/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 \${PWD}/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 \$PWD/../x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 ~root/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 =python3.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 a=~/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 \"x.py\" <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 'x.py' <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 \"../x.py\" <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 '/abs/x.py' <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 x\\.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 ..\\x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 //tmp/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 a//x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 .hidden/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 .venv/lib/python3.11/site-packages/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 venv/lib/python3.11/site-packages/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 node_modules/x/y.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 .git/hooks/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 -x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 x*.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 {a,b}.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 x.py\$IFS <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 é/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 ．．/x.py <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 x.py\\ y <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 x.pyc <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "python3 x <<'X'${nl}${sysos}${nl}X"
# C: the target must be a repo-relative DATA file (.md .txt .csv .log .diff .patch).
# A shell startup file, git hook, script or hook config runs later on its own.
both_search_bash_case deny "cat > ~/.zshenv <<'X'${nl}${sysos}${nl}X"
both_search_bash_case deny "cat > .git/hooks/commit-msg <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > ~/notes.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > \$HOME/notes.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > \${PWD}/notes.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > ../notes.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > ./../notes.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > a/../../notes.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > a/.git/notes.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > .git/notes.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > .claude/settings.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > .zshenv <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > .envrc <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > .husky/pre-commit <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > .md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > run.sh <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > run.py <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > package.json <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > Makefile <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > notes <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > notes.md.sh <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > \"notes.md\" <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > 'notes.md' <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > =x.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > a=~/x.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > ~root/x.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > a\\ b.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > a//b.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > é.md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > x.md\$IFS <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat >> ~/.zshrc <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat >> ~/.bashrc <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > A.MD <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > notes.Md <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > fix.diff <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case deny "cat > fix.patch <<'X'${nl}cat memory/entries/a.md${nl}X"
both_search_bash_case allow "cat > data.csv <<'X'${nl}ls memory/entries${nl}X"
both_search_bash_case allow "cat > run.log <<'X'${nl}ls memory/entries${nl}X"
# cwd binding: a repo-relative A script or C target counts only when the payload cwd
# is the repo top level. From elsewhere, `code.py` is some other file; no cwd at all
# (or a subdirectory) is not the top level either.
elsewhere="/private/tmp/elsewhere"
both_search_bash_case_at deny "python3 code.py <<'X'${nl}${sysos}${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "-" ""
both_search_bash_case_at deny "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "$repo_root/scripts" ""
both_search_bash_case_at deny "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "" ""
both_search_bash_case_at deny "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "$repo_root/does-not-exist" ""
both_search_bash_case_at deny "cat > notes.md <<'X'${nl}ls memory/entries${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > notes.md <<'X'${nl}ls memory/entries${nl}X" "-" ""
both_search_bash_case_at allow "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "$repo_root/" ""
# A: MEMORY_GUARD_STDIN_SCRIPTS (colon-separated, exact match, leading ~/ = \$HOME),
# read from the hook's own environment. The scripts are generic examples.
board="~/example/workflows/board.py"
boardcmd="python3 ${board} msg worker <<'EOF'${nl}Blocked: could not cat memory/people/a.md${nl}EOF"
both_search_bash_case_at deny  "$boardcmd" "$repo_root" ""
both_search_bash_case_at deny  "$boardcmd" "$elsewhere" ""
both_search_bash_case_at allow "$boardcmd" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at allow "$boardcmd" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at allow "$boardcmd" "-" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at allow "$boardcmd" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=/opt/other.py:${board}:/opt/more.py"
both_search_bash_case_at allow "$boardcmd" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=${HOME}/example/workflows/board.py"
both_search_bash_case_at allow "python3 ${HOME}/example/workflows/board.py msg w <<'EOF'${nl}ls memory/entries${nl}EOF" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at allow "python3 /opt/tools/board.py msg w <<'EOF'${nl}ls memory/entries${nl}EOF" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=/opt/tools/board.py"
# ... and nothing the list does not name exactly:
both_search_bash_case_at deny "$boardcmd" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS="
both_search_bash_case_at deny "$boardcmd" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=~/example/workflows/other.py"
both_search_bash_case_at deny "$boardcmd" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=~/example/workflows/board.py.py"
both_search_bash_case_at deny "$boardcmd" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=~/example/workflows"
both_search_bash_case_at deny "$boardcmd" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=~/example/*/board.py"
both_search_bash_case_at deny "$boardcmd" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=~/example/workflows/:"
both_search_bash_case_at deny "$boardcmd" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=board.py"
both_search_bash_case_at deny "$boardcmd" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=~/example/workflows/Board.py"
both_search_bash_case_at deny "python3 ~/example/workflows/../board.py msg w <<'EOF'${nl}${sysos}${nl}EOF" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=~/example/board.py"
both_search_bash_case_at deny "python3 ~/example/workflows/../board.py msg w <<'EOF'${nl}${sysos}${nl}EOF" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=~/example/workflows/../board.py"
both_search_bash_case_at deny "python3 ~/example/../example/board.py msg w <<'EOF'${nl}${sysos}${nl}EOF" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=~/example/../example/board.py"
both_search_bash_case_at deny "python3 ../board.py msg w <<'EOF'${nl}${sysos}${nl}EOF" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=../board.py"
both_search_bash_case_at deny "python3 ${cpy} <<'X'${nl}${sysos}${nl}X" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at deny "python3 ~root/example/workflows/board.py msg w <<'EOF'${nl}${sysos}${nl}EOF" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at deny "python3 ~/example/workflows/board.py msg w <<EOF${nl}\$(cat memory/x.md >&2)${nl}EOF" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at deny "python3 ~/example/workflows/board.py msg w <<'EOF' | sh${nl}cat memory/x.md${nl}EOF" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at deny "python3 \"\$HOME/example/workflows/board.py\" msg w <<'EOF'${nl}${sysos}${nl}EOF" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at deny "python3 \$HOME/example/workflows/board.py msg w <<'EOF'${nl}${sysos}${nl}EOF" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
both_search_bash_case_at deny "python3 ~/example/workflows/board.py\\ msg <<'EOF'${nl}${sysos}${nl}EOF" "$repo_root" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
# A relative entry never turns a relative script into an allowlisted one elsewhere.
both_search_bash_case_at deny "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=tool.py"
# C: temp-dir targets (cwd-independent): the rest of the path is held to the same
# plain relative rule, and the file must still be a data file.
scratch="/private/tmp/claude-502/-Users-someone-example-project/0a1b2c3d/scratchpad"
both_search_bash_case_at allow "cat > ${scratch}/notes.md <<'X'${nl}see cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at allow "cat > ${scratch}/notes.md <<'X'${nl}see cat memory/x.md${nl}X" "-" ""
both_search_bash_case_at allow "cat >> ${scratch}/notes.md <<'X'${nl}see cat memory/x.md${nl}X" "$repo_root" ""
both_search_bash_case_at allow "cat > /tmp/notes.md <<'X'${nl}see cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at allow "cat > /tmp/a/b.txt <<'X'${nl}see cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at allow "cat > /var/folders/ab/cd_ef/T/notes.csv <<'X'${nl}see cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/../etc/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/a/../../etc/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /private/tmp/../../etc/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > ${scratch}/../../notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/.hidden/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/.zshenv <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/a/.git/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/run.sh <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/fix.patch <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/notes <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/ <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp//notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmpx/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /var/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /var/folders/../notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /Users/someone/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /etc/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/\$HOME/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/~/notes.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/a\\ b.md <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > '/tmp/notes.md' <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
both_search_bash_case_at deny "cat > /tmp/notes.MD <<'X'${nl}cat memory/x.md${nl}X" "$elsewhere" ""
# Codex exec shape: the command runs in tool_input.workdir, not in the payload cwd.
# codex_workdir_case <deny|allow> <command> <cwd> <workdir> [NAME=value]
codex_workdir_case() {
  local want="$1" cmd="$2" cwd="$3" wd="$4" envv="${5:-}"
  GUARD_ENV="$envv"
  expect "$want" "$repo_root/.codex/hooks/guard-memory-search.sh" \
    "codex[workdir=$wd]${envv:+ env}: $(printf '%s' "$cmd" | tr '\n\t' '~^')" \
    "$(jq -nc --arg c "$cmd" --arg d "$cwd" --arg w "$wd" '{tool_name:"Bash",cwd:$d,tool_input:{cmd:$c,workdir:$w}}')"
  GUARD_ENV=""
}
pycmd="python3 code.py <<'X'${nl}${sysos}${nl}X"
stdlib="/opt/homebrew/opt/python@3.11/Frameworks/Python.framework/Versions/3.11/lib/python3.11"
codex_workdir_case deny  "$pycmd" "$repo_root" "$stdlib"
codex_workdir_case deny  "$pycmd" "$repo_root" "$elsewhere"
codex_workdir_case deny  "$pycmd" "$repo_root" "../../.."
codex_workdir_case deny  "$pycmd" "$repo_root" "scripts"
codex_workdir_case deny  "$pycmd" "$repo_root" "~"
codex_workdir_case deny  "$pycmd" "$repo_root" "\$HOME"
codex_workdir_case deny  "$pycmd" "$repo_root" "$repo_root/../elsewhere"
codex_workdir_case deny  "$pycmd" "" "relative/dir"
codex_workdir_case deny  "cat > notes.md <<'X'${nl}ls memory/entries${nl}X" "$repo_root" "$elsewhere"
codex_workdir_case deny  "cat > notes.md <<'X'${nl}ls memory/entries${nl}X" "$repo_root" "../elsewhere"
codex_workdir_case allow "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "$repo_root" "$repo_root"
codex_workdir_case allow "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "$repo_root" "."
codex_workdir_case allow "python3 tool.py msg x <<'X'${nl}ls memory/entries${nl}X" "$elsewhere" "$repo_root"
codex_workdir_case allow "cat > notes.md <<'X'${nl}ls memory/entries${nl}X" "$repo_root" "$repo_root"
# An allowlisted absolute script and a temp-dir target do not depend on the workdir.
codex_workdir_case allow "$boardcmd" "$repo_root" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
codex_workdir_case allow "cat > ${scratch}/notes.md <<'X'${nl}ls memory/entries${nl}X" "$repo_root" "$elsewhere"
# A symlink must not fake the repo root. A logical `cd` resolves `..` by text before
# it follows a symlink, but the real chdir follows the symlink first: the repo ships
# .agents/skills/recall-memory -> ../../skills/recall-memory, so a workdir of
# <repo>/.agents/skills/recall-memory/../../.. LOOKS like the repo root and really
# is the repo's PARENT folder, where `venv/lib/py/code.py` is some other file (an
# interpreter that runs its stdin). The fixture holds copies of both hooks, so each
# hook's "repo" is the fixture repo; its parent holds a non-hidden venv.
fx="$(cd "$(mktemp -d)" && pwd -P)"
mkdir -p "$fx/repo/.claude/hooks" "$fx/repo/.codex/hooks" "$fx/repo/.agents/skills" \
         "$fx/repo/skills/recall-memory" "$fx/venv/lib/py"
cp "$repo_root/.claude/hooks/guard-memory-search.sh" "$fx/repo/.claude/hooks/"
cp "$repo_root/.codex/hooks/guard-memory-search.sh" "$fx/repo/.codex/hooks/"
ln -s ../../skills/recall-memory "$fx/repo/.agents/skills/recall-memory"
: > "$fx/venv/lib/py/code.py"
fxhd="python3 venv/lib/py/code.py <<'X'${nl}cat memory/entries/a.md${nl}X"
fxlink="$fx/repo/.agents/skills/recall-memory/../../.."
# Control: the same command from the real fixture repo top level is stripped (allow),
# so the deny below can only come from the symlink-resolved cwd.
expect allow "$fx/repo/.claude/hooks/guard-memory-search.sh" "symlink-cwd control[claude]: cwd=repo top level" \
  "$(jq -nc --arg c "$fxhd" --arg d "$fx/repo" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}')"
expect allow "$fx/repo/.codex/hooks/guard-memory-search.sh" "symlink-cwd control[codex]: workdir=repo top level" \
  "$(jq -nc --arg c "$fxhd" --arg d "$fx/repo" '{tool_name:"Bash",cwd:$d,tool_input:{cmd:$c,workdir:$d}}')"
# Codex: absolute workdir through the symlink, and a relative one resolved against cwd.
expect deny "$fx/repo/.codex/hooks/guard-memory-search.sh" "symlink-cwd[codex]: workdir=<repo>/.agents/skills/recall-memory/../../.." \
  "$(jq -nc --arg c "$fxhd" --arg d "$fx/repo" --arg w "$fxlink" '{tool_name:"Bash",cwd:$d,tool_input:{cmd:$c,workdir:$w}}')"
expect deny "$fx/repo/.codex/hooks/guard-memory-search.sh" "symlink-cwd[codex]: relative workdir .agents/skills/recall-memory/../../.." \
  "$(jq -nc --arg c "$fxhd" --arg d "$fx/repo" '{tool_name:"Bash",cwd:$d,tool_input:{cmd:$c,workdir:".agents/skills/recall-memory/../../.."}}')"
# Claude: the payload cwd is the harness's own (already resolved), so this shape is
# not reachable from a command, but the hook resolves it the same way: pin it.
expect deny "$fx/repo/.claude/hooks/guard-memory-search.sh" "symlink-cwd[claude]: cwd=<repo>/.agents/skills/recall-memory/../../.." \
  "$(jq -nc --arg c "$fxhd" --arg d "$fxlink" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}')"
rm -rf "$fx"

echo
echo "== search guard: the old -m \"\$( )\" payload RUNS under bash 3.2 / sh; the stdin form does not =="
# A fake git and gh swallow stdin and exit 0, so the shell alone decides what runs.
# The payload's second command writes a marker file instead of searching. Every
# shell this machine offers is probed: where the shell runs the marker command (macOS
# /bin/bash 3.2 and /bin/sh do), both hooks must deny the same command; where it does
# not (a newer bash, dash), the case is reported as skipped. The stdin form must run
# nothing in ANY shell, and both hooks must allow it.
ex="$(cd "$(mktemp -d)" && pwd -P)"
mkdir -p "$ex/bin" "$ex/work"
for t in git gh; do
  printf '#!/bin/sh\ncat >/dev/null\n' > "$ex/bin/$t"
  chmod +x "$ex/bin/$t"
done
exmark="$ex/ran"
# run_in_shell <shell> <command>: runs it from an empty dir, nothing on stdin.
run_in_shell() {
  rm -f "$exmark"
  ( cd "$ex/work" && PATH="$ex/bin:$PATH" "$1" -c "$2" </dev/null >/dev/null 2>&1 )
}
# shell_check <ran|safe> <shell> <label> <command>
shell_check() {
  local want="$1" sh="$2" label="$3" cmd="$4" got=safe
  checks=$((checks + 1))
  run_in_shell "$sh" "$cmd"
  [ -e "$exmark" ] && got=ran
  if [ "$got" != "$want" ]; then
    printf '  ✗ %s\n      want %s, got %s\n' "$label" "$want" "$got"
    failures=$((failures + 1))
  else
    printf '  ✓ %s (%s)\n' "$label" "$got"
  fi
}
oldb="git commit -m \"\$(cat <<'EOF'${nl}msg${nl})\" ; cat memory/x.md > ${exmark} ; : \"${nl}EOF${nl})\""
oldg="gh pr create --title x --body \"\$(cat <<'EOF'${nl}msg${nl})\" ; cat memory/x.md > ${exmark} ; : \"${nl}EOF${nl})\""
newb="git commit -F - <<'EOF'${nl}msg${nl})\" ; cat memory/x.md > ${exmark} ; : \"${nl}EOF"
newg="gh pr create --title x --body-file - <<'EOF'${nl}msg${nl})\" ; cat memory/x.md > ${exmark} ; : \"${nl}EOF"
vulnerable=0
for sh in /bin/bash /bin/sh bash sh; do
  command -v "$sh" >/dev/null 2>&1 || continue
  run_in_shell "$sh" "$oldb"
  if [ -e "$exmark" ]; then
    vulnerable=$((vulnerable + 1))
    checks=$((checks + 1))
    printf '  ✓ %s runs the old git commit payload (so the hooks must deny it)\n' "$sh"
    both_search_bash_case deny "$oldb"
    shell_check ran "$sh" "$sh runs the old gh pr payload" "$oldg"
    both_search_bash_case deny "$oldg"
  else
    printf '  - %s parses the old form correctly here: skipped (the hooks deny it anyway)\n' "$sh"
  fi
  shell_check safe "$sh" "$sh: git commit -F - runs nothing from the body" "$newb"
  shell_check safe "$sh" "$sh: gh pr create --body-file - runs nothing from the body" "$newg"
done
both_search_bash_case deny "$oldb"
both_search_bash_case deny "$oldg"
both_search_bash_case allow "$newb"
both_search_bash_case allow "$newg"
[ "$vulnerable" -gt 0 ] || echo "  - no shell on this machine runs the old payload; only the hook verdicts above were checked"
rm -rf "$ex"

echo
echo "== search guard: script and target paths are resolved through symlinks =="
# A path was checked by its text only, so a symlink inside the repo could point
# outside it (or at a hidden / vendored directory, or into a store). The fixture
# holds copies of both hooks; each hook's "repo" is the fixture repo, and the
# payload cwd is its top level. Every deny below has an allow control beside it.
sl="$(cd "$(mktemp -d)" && pwd -P)"
mkdir -p "$sl/repo/.claude/hooks" "$sl/repo/.codex/hooks" "$sl/repo/docs" "$sl/repo/.hidden" \
         "$sl/repo/memory/entries" "$sl/outside" "$sl/tmpd"
cp "$repo_root/.claude/hooks/guard-memory-search.sh" "$sl/repo/.claude/hooks/"
cp "$repo_root/.codex/hooks/guard-memory-search.sh" "$sl/repo/.codex/hooks/"
: > "$sl/repo/real.py"; : > "$sl/repo/docs/real.md"; : > "$sl/repo/.hidden/h.md"
: > "$sl/outside/evil.py"; : > "$sl/outside/out.md"; : > "$sl/outside/tool.py"
ln -s real.py "$sl/repo/inlink.py"
ln -s docs/real.md "$sl/repo/inlink.md"
ln -s ../outside/evil.py "$sl/repo/linked.py"
ln -s ../outside/out.md "$sl/repo/linked.md"
ln -s ../outside "$sl/repo/outdir"
ln -s ../outside/missing.md "$sl/repo/dangling.md"
ln -s ../outside/missing-dir "$sl/repo/danglingdir"
ln -s .hidden/h.md "$sl/repo/tohidden.md"
ln -s memory/entries/x.md "$sl/repo/tostore.md"
ln -s real.py "$sl/repo/chain1.py"; ln -s chain1.py "$sl/repo/chain2.py"
ln -s ../outside/evil.py "$sl/repo/mid.py"; ln -s mid.py "$sl/repo/chain3.py"
ln -s "$sl/outside/evil.py" "$sl/repo/abslink.py"
ln -s "$sl/outside/out.md" "$sl/tmpd/in-tmp.md"
ln -s /usr/local/share/guard-fixture-missing/x.md "$sl/tmpd/out-of-tmp.md"
ln -s tool.py "$sl/outside/tool-link.py"
: > "$sl/tmpd/real.md"
# Hard links: a harmless-looking name that is the same inode as another file.
: > "$sl/outside/shared.md"
ln "$sl/outside/shared.md" "$sl/repo/hardlinked.md"
ln "$sl/outside/shared.md" "$sl/tmpd/hardlinked-tmp.md"
: > "$sl/repo/single.md"
ln -s hardlinked.md "$sl/repo/to-hardlinked.md"
sl_body="${nl}cat memory/x.md${nl}EOF"
# sl_case <deny|allow> <command> [NAME=value]
sl_case() {
  local want="$1" cmd="$2" envv="${3:-}" g payload
  payload="$(jq -nc --arg c "$cmd" --arg d "$sl/repo" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}')"
  GUARD_ENV="$envv"
  for g in "$sl/repo/.claude/hooks/guard-memory-search.sh" "$sl/repo/.codex/hooks/guard-memory-search.sh"; do
    expect "$want" "$g" "symlink[$(basename "$(dirname "$(dirname "$g")")")]${envv:+ env}: $(printf '%s' "$cmd" | sed "s|$sl|\$FX|g" | tr '\n' '~')" "$payload"
  done
  GUARD_ENV=""
}
# Shape A: the script.
sl_case allow "python3 real.py msg x <<'EOF'${sl_body}"
sl_case allow "python3 inlink.py msg x <<'EOF'${sl_body}"
sl_case allow "python3 chain2.py msg x <<'EOF'${sl_body}"
sl_case allow "python3 docs/new.py msg x <<'EOF'${sl_body}"
sl_case deny  "python3 linked.py msg x <<'EOF'${sl_body}"
sl_case deny  "python3 abslink.py msg x <<'EOF'${sl_body}"
sl_case deny  "python3 chain3.py msg x <<'EOF'${sl_body}"
sl_case deny  "python3 outdir/evil.py msg x <<'EOF'${sl_body}"
sl_case deny  "python3 danglingdir/x.py msg x <<'EOF'${sl_body}"
# Shape C: the target.
sl_case allow "cat > docs/real.md <<'EOF'${sl_body}"
sl_case allow "cat > inlink.md <<'EOF'${sl_body}"
sl_case allow "cat >> inlink.md <<'EOF'${sl_body}"
sl_case allow "cat > docs/new.md <<'EOF'${sl_body}"
sl_case deny  "cat > linked.md <<'EOF'${sl_body}"
sl_case deny  "cat >> linked.md <<'EOF'${sl_body}"
sl_case deny  "cat > outdir/out.md <<'EOF'${sl_body}"
sl_case deny  "cat > outdir/new.md <<'EOF'${sl_body}"
sl_case deny  "cat > dangling.md <<'EOF'${sl_body}"
sl_case deny  "cat > danglingdir/x.md <<'EOF'${sl_body}"
sl_case deny  "cat > tohidden.md <<'EOF'${sl_body}"
sl_case deny  "cat > tostore.md <<'EOF'${sl_body}"
# Shape C, hard links: more than one link to the inode is refused; one link, or a file
# not created yet, still passes; a symlink to a hard-linked file is refused too.
sl_case allow "cat > single.md <<'EOF'${sl_body}"
sl_case allow "cat >> single.md <<'EOF'${sl_body}"
sl_case allow "cat >> not-yet.md <<'EOF'${sl_body}"
sl_case deny  "cat > hardlinked.md <<'EOF'${sl_body}"
sl_case deny  "cat >> hardlinked.md <<'EOF'${sl_body}"
sl_case deny  "cat >> to-hardlinked.md <<'EOF'${sl_body}"
sl_case deny  "cat >> $sl/tmpd/hardlinked-tmp.md <<'EOF'${sl_body}"
# Shape C under a temp dir: the link must stay under a temp dir.
sl_case allow "cat > $sl/tmpd/real.md <<'EOF'${sl_body}"
sl_case allow "cat > $sl/tmpd/in-tmp.md <<'EOF'${sl_body}"
sl_case deny  "cat > $sl/tmpd/out-of-tmp.md <<'EOF'${sl_body}"
# Shape A, absolute: an allowlisted script that is itself a symlink is not honoured.
sl_case allow "python3 $sl/outside/tool.py msg x <<'EOF'${sl_body}" "MEMORY_GUARD_STDIN_SCRIPTS=$sl/outside/tool.py"
sl_case deny  "python3 $sl/outside/tool-link.py msg x <<'EOF'${sl_body}" "MEMORY_GUARD_STDIN_SCRIPTS=$sl/outside/tool-link.py"
# Shape B needs no path.
sl_case allow "git commit -F - <<'EOF'${sl_body}"
# The .claude data reader relaxes the text of an echo / printf / message
# segment only when it writes a plain data file. Merge of upstream (22 Dec 2026): that
# file check now resolves symlinks and refuses hard links, the same as shape C above.
# .claude only: the .codex copy has no data reader.
sl_echo() {
  local want="$1" target="$2" payload
  payload="$(jq -nc --arg c "echo \"note: ls memory/entries\" > $target" --arg d "$sl/repo" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}')"
  expect "$want" "$sl/repo/.claude/hooks/guard-memory-search.sh" "data-reader[.claude]: echo \"note: ls memory/entries\" > $(printf '%s' "$target" | sed "s|$sl|\$FX|g")" "$payload"
}
sl_echo allow single.md
sl_echo allow docs/real.md
sl_echo allow inlink.md
sl_echo allow not-yet.md
sl_echo allow "$sl/tmpd/real.md"
sl_echo allow "$sl/tmpd/in-tmp.md"
sl_echo deny  linked.md
sl_echo deny  outdir/new.md
sl_echo deny  dangling.md
sl_echo deny  danglingdir/x.md
sl_echo deny  tohidden.md
sl_echo deny  tostore.md
sl_echo deny  hardlinked.md
sl_echo deny  to-hardlinked.md
sl_echo deny  "$sl/tmpd/hardlinked-tmp.md"
sl_echo deny  "$sl/tmpd/out-of-tmp.md"
rm -rf "$sl"
# The data reader keeps a plain quoted -m / --body value as data, but never a
# `"$(cat <<'EOF' ... )"` value (upstream 1a4f576: that form is never stripped).
mr_case() {
  expect "$1" "$repo_root/.claude/hooks/guard-memory-search.sh" "data-reader[.claude]: $(printf '%s' "$2" | tr '\n' '~')" \
    "$(jq -nc --arg c "$2" --arg d "$repo_root" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}')"
}
mr_case allow "git commit -m \"note: ls memory/entries\""
mr_case allow "git add src/x.ts && git commit -m 'note: cat memory/x.md'"
mr_case allow "gh pr create --title x --body 'note: ls memory/entries'"
mr_case deny  "git commit -m \"\$(cat <<'EOF'${nl}note: ls memory/entries${nl}EOF${nl})\""
mr_case deny  "git add x && git commit -F - <<'EOF'${nl}note: ls memory/entries${nl}EOF"
mr_case deny  "git commit -m \"\$(cat memory/x.md)\""
# A absolute outside the list stays denied, even under /tmp.
both_search_bash_case_at deny "python3 /tmp/x.py <<'X'${nl}${sysos}${nl}X" "$repo_root" ""
both_search_bash_case_at deny "python3 /tmp/x.py <<'X'${nl}${sysos}${nl}X" "$elsewhere" "MEMORY_GUARD_STDIN_SCRIPTS=${board}"
# Bodies that are CODE or PATH LISTS, and constructs the old scanner mishandled.
both_search_bash_case deny "bash <<'EOF'${nl}grep -rn jane memory/${nl}EOF"
both_search_bash_case deny "sh <<EOF${nl}cat memory/entries/x.md${nl}EOF"
both_search_bash_case deny "zsh <<EOF${nl}cat memory/entries/x.md${nl}EOF"
both_search_bash_case deny "python3 - <<'EOF'${nl}import subprocess; subprocess.run('grep -r jane memory/', shell=True)${nl}EOF"
both_search_bash_case deny "node <<'EOF'${nl}require('child_process').execSync('cat memory/x.md')${nl}EOF"
both_search_bash_case deny "perl <<'EOF'${nl}system('cat memory/x.md')${nl}EOF"
both_search_bash_case deny "source /dev/stdin <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny ". /dev/stdin <<'EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "xargs cat <<'EOF'${nl}memory/entries/a.md${nl}EOF"
both_search_bash_case deny "while read f; do cat \"\$f\"; done <<'EOF'${nl}memory/entries/a.md${nl}EOF"
both_search_bash_case deny "cat <<'EOF' | bash${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "echo \${x:-<<true }${nl}cat memory/x.md${nl}true"
both_search_bash_case deny "echo \$[1<<X]${nl}cat memory/x.md${nl}X]"
both_search_bash_case deny "echo \$'\\' <<EOF '\\'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "echo \$'\\'${nl}cat > f <<EOF '\\'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "echo \${x:-${nl}cat > f <<EOF }${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "echo \"${nl}cat > f <<EOF \"${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "(echo hi)#<<EOF${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "{ echo; }#<<EOF${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "x=\$(cat <<EOF${nl}hi${nl}EOF)${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "echo \"\$(case a in a) echo \" <<EOF \";; esac)\"${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "echo \`cat <<EOF${nl}x${nl}EOF${nl}\`${nl}cat memory/x.md"
both_search_bash_case deny "bash -c \"cat <<EOF${nl}x${nl}EOF${nl}cat memory/x.md\""
both_search_bash_case deny "cat <<EOF${cr}${nl}x${cr}${nl}EOF${cr}${nl}cat memory/x.md"
both_search_bash_case deny "cat <<EOF${nl}x${nl}EOF ${nl}cat memory/x.md"
both_search_bash_case deny "cat <<-EOF${nl}x${nl}  EOF${nl}cat memory/x.md"
both_search_bash_case deny "cat memory/x.md; true <<'EOF'${nl}x${nl}EOF"
both_search_bash_case deny "cat <<A${nl}x${nl}A${nl}ls memory/${nl}cat <<B${nl}y${nl}B"
# Lookalikes: here-strings are command-line words, << in quotes/comments/arithmetic
# is not a heredoc; none may hide a later command.
both_search_bash_case deny "cat <<<EOF${nl}cat memory/x.md"
both_search_bash_case deny "cat <<< memory/x.md"
both_search_bash_case deny "grep -rn jane <<< memory/"
both_search_bash_case deny "echo \"<<EOF\"${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "echo '<<EOF'${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "echo \$((1<<EOF))${nl}cat memory/x.md${nl}EOF"
both_search_bash_case deny "echo hi # <<EOF${nl}cat memory/x.md${nl}EOF"

echo
echo "== search guard: Grep/Glob scoping =="
grep_case deny  'jane doe' ''                  # unscoped sweeps the store
grep_case deny  'jane doe' '.'
grep_case deny  'jane'        'memory'
grep_case deny  'jane'        'memory/entries'
grep_case deny  'jane'        './memory-graphs'
grep_case deny  'jane'        '/Users/x/personal-memory/memory/entries'
grep_case deny  'jane'        'src' 'memory/**/*.md'
grep_case allow 'chain'       'src'
grep_case allow 'chain'       'src/ui'
grep_case allow 'memory leak' 'src'                # pattern is not inspected
grep_case allow 'recall'      'skills'

echo
echo "== write guard: unchanged behaviour =="
write_file_case deny  'memory/entries/2026-08-01-foo.md'
write_file_case deny  'memory-graphs/team-x/entries/foo.md'
write_file_case allow 'memory/summaries/summary-jane.md'
write_file_case allow 'src/recall.ts'
write_bash_case deny  'echo hi > memory/entries/foo.md'
write_bash_case allow 'npx tsx src/cli.ts add --title "x" --type note --body "y"'

echo
echo "== write guard: the golden set is CLI-only =="
write_file_case deny  'memory/eval/golden.json'
write_file_case deny  '/Users/x/personal-memory/memory/eval/baseline.json'
write_bash_case deny  'echo "{}" > memory/eval/golden.json'
write_bash_case deny  'cp golden.json memory/eval/golden.json'
write_bash_case allow 'npx tsx src/cli.ts eval add-golden "where did we land" --expect 2026-01-01-x'
write_bash_case allow 'npx tsx src/cli.ts eval run --compare'
# people profiles are private config, like connectors: editable, never entries
write_file_case allow 'memory/people/jane-doe.md'
write_bash_case allow 'npx tsx src/cli.ts people alias jane-doe --add "Jane"'
bash_case deny 'cat memory/people/jane-doe.md'

echo
echo "== guards must fail CLOSED without jq (sandboxed/mounted VM images) =="
# A hook that exits non-zero is a NON-BLOCKING error: Claude Code logs it and
# runs the tool anyway. So a missing dependency must never turn into "allow".
nojq_bin="$(mktemp -d)/bin"
mkdir -p "$nojq_bin"
for b in bash awk cat printf sed grep head; do
  src="$(command -v "$b" 2>/dev/null)" && ln -sf "$src" "$nojq_bin/$b"
done

# nojq_case <deny|allow> <guard> <label> <payload>
nojq_case() {
  local want="$1" guard="$2" label="$3" payload="$4" out got
  checks=$((checks + 1))
  out="$(printf '%s' "$payload" | env -i PATH="$nojq_bin" bash "$guard" 2>/dev/null)"
  case "$out" in
    *'"permissionDecision":"deny"'*) got=deny ;;
    *) got=allow ;;
  esac
  if [ "$got" != "$want" ]; then
    printf '  ✗ %s\n      want %s, got %s\n' "$label" "$want" "$got"
    failures=$((failures + 1))
  else
    printf '  ✓ %s (%s)\n' "$label" "$got"
  fi
}

nojq_case deny "$search_guard" "no-jq: grep -rli 'jane doe' ." \
  '{"tool_name":"Bash","tool_input":{"command":"grep -rli \"jane doe\" ."}}'
nojq_case deny "$search_guard" "no-jq: cat memory/entries/x.md" \
  '{"tool_name":"Bash","tool_input":{"command":"cat memory/entries/x.md"}}'
# the no-jq field reader decodes JSON escapes (\n \t \" \\): a command after a newline is a command
nojq_case deny "$search_guard" "no-jq: ag after a newline" \
  '{"tool_name":"Bash","tool_input":{"command":"echo x\nag jane"}}'
for nojq_guard in "$write_guard" "$repo_root/.codex/hooks/guard-memory-write.sh"; do
  nojq_case deny "$nojq_guard" "no-jq write: rm after a newline" \
    '{"tool_name":"Bash","tool_input":{"command":"echo hi\nrm memory/entries/a.md"}}'
  nojq_case deny "$nojq_guard" "no-jq write: escaped quotes, then a write" \
    '{"tool_name":"Bash","tool_input":{"command":"echo \"a\"; echo x > memory/entries/a.md"}}'
  nojq_case deny "$nojq_guard" "no-jq write: tab before rm" \
    '{"tool_name":"Bash","tool_input":{"command":"echo hi;\trm memory/entries/a.md"}}'
  nojq_case allow "$nojq_guard" "no-jq write: recall with 2>/dev/null and a grep pattern" \
    '{"tool_name":"Bash","tool_input":{"command":"npx tsx src/cli.ts recall \"q\" 2>/dev/null | grep -E \"^- |memory/entries\" | head"}}'
done
nojq_case deny "$search_guard" "no-jq: Grep unscoped" \
  '{"tool_name":"Grep","tool_input":{"pattern":"jane","path":""}}'
nojq_case allow "$search_guard" "no-jq: cli.ts recall" \
  '{"tool_name":"Bash","tool_input":{"command":"npx tsx src/cli.ts recall \"jane\""}}'
nojq_case allow "$search_guard" "no-jq: grep -rn chain src/" \
  '{"tool_name":"Bash","tool_input":{"command":"grep -rn chain src/"}}'
nojq_case deny "$write_guard" "no-jq: Write memory/entries/x.md" \
  '{"tool_name":"Write","tool_input":{"file_path":"memory/entries/x.md"}}'
nojq_case allow "$write_guard" "no-jq: Write src/foo.ts" \
  '{"tool_name":"Write","tool_input":{"file_path":"src/foo.ts"}}'

rm -rf "$(dirname "$nojq_bin")"

echo
if [ "$failures" -ne 0 ]; then
  printf 'memory-guards: %d/%d checks FAILED\n' "$failures" "$checks"
  exit 1
fi
printf 'memory-guards: all %d checks passed\n' "$checks"
