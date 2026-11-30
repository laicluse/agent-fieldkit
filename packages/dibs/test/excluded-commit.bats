#!/usr/bin/env bats

load helpers

setup() {
  dibs_clear_ambient_identity
  unset CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID PLUGIN_ROOT DIBS_ALLOW_FOREIGN_COMMIT
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  HOOK="$REPO_ROOT/packages/dibs/hooks/occupancy.sh"
  export DIBS_BIN="$REPO_ROOT/packages/dibs/bin/dibs"
  export CLAUDE_PLUGIN_ROOT="$REPO_ROOT/packages/dibs"
  export DIBS_EXCLUDED_COMMIT_MODULE="$REPO_ROOT/packages/dibs/bin/excluded-commit.mjs"
  export LAICLUSE_HOME="$BATS_TEST_TMPDIR/laicluse"
  export DIBS_DESCRIPTION="excluded commit test"
  export HOME="$BATS_TEST_TMPDIR/home"
  REPO="$HOME/shared"
  HOOKS="$BATS_TEST_TMPDIR/git-hooks"
  mkdir -p "$REPO/docs" "$LAICLUSE_HOME/dibs" "$HOOKS"
  printf '#!/bin/bash\nexec "%s" "%s" guard-commit\n' "$(command -v node)" "$REPO_ROOT/packages/git-discipline/bin/git-discipline" > "$HOOKS/pre-commit"
  chmod +x "$HOOKS/pre-commit"
  git -C "$REPO" init -q -b main
  git -C "$REPO" config user.email test@example.invalid
  git -C "$REPO" config user.name Test
  git -C "$REPO" config init.defaultBranch main
  git -C "$REPO" config codingAgent.git.branchPolicy trunk
  git -C "$REPO" config core.hooksPath /dev/null
  printf 'a\n' > "$REPO/mine.md"
  printf 'b\n' > "$REPO/theirs.md"
  printf 'c\n' > "$REPO/docs/both.md"
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm init
  git -C "$REPO" config core.hooksPath "$HOOKS"
  REPO="$(cd "$REPO" && pwd -P)"
  printf '%s\n' "$REPO" > "$LAICLUSE_HOME/dibs/excludes"
}

tool_event() {
  local event="$1" session="$2" file="$3"
  jq -nc --arg e "$event" --arg s "$session" --arg cwd "$REPO" --arg f "$REPO/$file" \
    '{hook_event_name:$e, tool_name:"Edit", cwd:$cwd, session_id:$s, tool_input:{file_path:$f, old_string:"x", new_string:"y"}}' \
    | bash "$HOOK"
}

edit_as() {
  local session="$1" file="$2" text="${3:-changed by $1}"
  tool_event PreToolUse "$session" "$file"
  printf '%s\n' "$text" >> "$REPO/$file"
  tool_event PostToolUse "$session" "$file"
}

commit_as() {
  local session="$1"
  shift
  CLAUDE_CODE_SESSION_ID="$session" git -C "$REPO" "$@"
}

bash_gate() {
  jq -nc --arg cwd "$REPO" --arg c "$1" \
    '{hook_event_name:"PreToolUse", tool_name:"Bash", cwd:$cwd, session_id:"sess-me", tool_input:{command:$c}}' \
    | bash "$HOOK"
}

@test "a session commits the file it wrote" {
  edit_as sess-me mine.md
  git -C "$REPO" add mine.md
  run commit_as sess-me commit -qm "Mine"
  [ "$status" -eq 0 ]
}

@test "the Circus incident: committing another session's staged and unstaged work is refused and the index stays" {
  edit_as sess-other theirs.md
  git -C "$REPO" add theirs.md
  edit_as sess-other docs/both.md
  edit_as sess-me mine.md
  git -C "$REPO" add mine.md docs/both.md
  local before
  before="$(git -C "$REPO" diff --cached --name-only | sort | tr '\n' ' ')"
  run commit_as sess-me commit -qm "Everything"
  [ "$status" -ne 0 ]
  [[ "$output" == *"theirs.md"* ]] || false
  [[ "$output" == *"docs/both.md"* ]] || false
  [ "$(git -C "$REPO" diff --cached --name-only | sort | tr '\n' ' ')" = "$before" ]
  [ "$(git -C "$REPO" rev-list --count HEAD)" -eq 1 ]
}

@test "committing only this session's file by path passes and leaves the other staging in place" {
  edit_as sess-other theirs.md
  git -C "$REPO" add theirs.md
  edit_as sess-me mine.md
  run commit_as sess-me commit -qm "Mine" --only -- mine.md
  [ "$status" -eq 0 ]
  [ "$(git -C "$REPO" show --name-only --format= HEAD)" = "mine.md" ]
  [ "$(git -C "$REPO" diff --cached --name-only)" = "theirs.md" ]
}

@test "a file that already held another session's change is refused as mixed" {
  edit_as sess-other docs/both.md
  edit_as sess-me docs/both.md
  run commit_as sess-me commit -qm "Both" --only -- docs/both.md
  [ "$status" -ne 0 ]
  [[ "$output" == *"also hold changes"* ]] || false
}

@test "a change another session made after this session's edit is refused" {
  edit_as sess-me mine.md
  edit_as sess-other mine.md
  run commit_as sess-me commit -qm "Mine" --only -- mine.md
  [ "$status" -ne 0 ]
  [[ "$output" == *"mine.md"* ]] || false
}

@test "a tool call that did not change the file gives no ownership" {
  tool_event PreToolUse sess-me mine.md
  tool_event PostToolUse sess-me mine.md
  printf 'generated\n' >> "$REPO/mine.md"
  run commit_as sess-me commit -qm "Generated" --only -- mine.md
  [ "$status" -ne 0 ]
}

@test "ownership lapses once that version is committed" {
  edit_as sess-me mine.md
  commit_as sess-me commit -qm "Mine" --only -- mine.md
  printf 'generated\n' >> "$REPO/mine.md"
  run commit_as sess-me commit -qm "Generated" --only -- mine.md
  [ "$status" -ne 0 ]
}

@test "a session that keeps editing its own file still owns it" {
  edit_as sess-me mine.md "first"
  edit_as sess-me mine.md "second"
  run commit_as sess-me commit -qm "Mine" --only -- mine.md
  [ "$status" -eq 0 ]
}

@test "a deletion this session made is its own" {
  tool_event PreToolUse sess-me mine.md
  rm "$REPO/mine.md"
  tool_event PostToolUse sess-me mine.md
  git -C "$REPO" add mine.md
  run commit_as sess-me commit -qm "Remove mine"
  [ "$status" -eq 0 ]
}

@test "a Codex session commits its own file even when Claude markers are also set" {
  export PLUGIN_ROOT="$REPO_ROOT/packages/dibs" CODEX_THREAD_ID=thread-1
  edit_as codex-sess mine.md
  git -C "$REPO" add mine.md
  run env CLAUDE_CODE_SESSION_ID=some-claude git -C "$REPO" commit -qm "Mine"
  [ "$status" -eq 0 ]
}

@test "a Codex session cannot commit the work of the Claude session it runs under" {
  edit_as claude-parent mine.md
  git -C "$REPO" add mine.md
  run env CLAUDE_CODE_SESSION_ID=claude-parent CODEX_THREAD_ID=thread-1 git -C "$REPO" commit -qm "Mine"
  [ "$status" -ne 0 ]
}

@test "a failed tool call does not confirm a later foreign change through another call" {
  jq -nc --arg cwd "$REPO" --arg f "$REPO/theirs.md" \
    '{hook_event_name:"PreToolUse", tool_name:"Edit", cwd:$cwd, session_id:"sess-me", tool_use_id:"call-1", tool_input:{file_path:$f, old_string:"x", new_string:"y"}}' | bash "$HOOK"
  printf 'other\n' >> "$REPO/theirs.md"
  jq -nc --arg cwd "$REPO" --arg f "$REPO/mine.md" \
    '{hook_event_name:"PreToolUse", tool_name:"Edit", cwd:$cwd, session_id:"sess-me", tool_use_id:"call-2", tool_input:{file_path:$f, old_string:"x", new_string:"y"}}' | bash "$HOOK"
  printf 'mine\n' >> "$REPO/mine.md"
  jq -nc --arg cwd "$REPO" --arg f "$REPO/mine.md" \
    '{hook_event_name:"PostToolUse", tool_name:"Edit", cwd:$cwd, session_id:"sess-me", tool_use_id:"call-2", tool_input:{file_path:$f, old_string:"x", new_string:"y"}}' | bash "$HOOK"
  run commit_as sess-me commit -qm "Theirs" --only -- theirs.md
  [ "$status" -ne 0 ]
  run commit_as sess-me commit -qm "Mine" --only -- mine.md
  [ "$status" -eq 0 ]
}

@test "ownership does not come back after a revert" {
  edit_as sess-me mine.md "version b"
  commit_as sess-me commit -qm "B" --only -- mine.md
  git -C "$REPO" revert --no-edit HEAD >/dev/null
  printf 'version b\n' >> "$REPO/mine.md"
  run commit_as sess-me commit -qm "B again" --only -- mine.md
  [ "$status" -ne 0 ]
}

@test "an own symlink and an own file under eol normalisation commit" {
  printf '* text eol=crlf\n' > "$REPO/.gitattributes"
  git -C "$REPO" add .gitattributes
  git -C "$REPO" -c core.hooksPath=/dev/null commit -qm attributes
  edit_as sess-me mine.md
  tool_event PreToolUse sess-me link.md
  ln -s mine.md "$REPO/link.md"
  tool_event PostToolUse sess-me link.md
  git -C "$REPO" add mine.md link.md
  run commit_as sess-me commit -qm "Mine"
  [ "$status" -eq 0 ]
}

@test "a large commit with foreign work is still refused within the budget" {
  for i in $(seq 1 300); do printf 'x\n' > "$REPO/gen-$i.md"; done
  git -C "$REPO" add gen-*.md
  run commit_as sess-me commit -qm "Generated"
  [ "$status" -ne 0 ]
  [[ "$output" == *"gen-1.md"* ]] || false
}

@test "a person without an agent session is not checked" {
  edit_as sess-other theirs.md
  git -C "$REPO" add theirs.md
  run git -C "$REPO" commit -qm "Human commit"
  [ "$status" -eq 0 ]
}

@test "a repository that is not excluded is not checked" {
  : > "$LAICLUSE_HOME/dibs/excludes"
  printf 'x\n' >> "$REPO/theirs.md"
  git -C "$REPO" add theirs.md
  run commit_as sess-me commit -qm "Elsewhere"
  [ "$status" -eq 0 ]
}

@test "a merge commit takes the merged result but not another session's work" {
  plain() { git -C "$REPO" -c core.hooksPath=/dev/null "$@"; }
  printf 'one\n' > "$REPO/config.json"
  plain add config.json
  plain commit -qm "Config"
  plain checkout -q -b side
  printf 'side\n' >> "$REPO/docs/both.md"
  printf 'one\nside\n' > "$REPO/config.json"
  plain commit -qam "Side"
  plain checkout -q main
  printf 'main\n' >> "$REPO/docs/both.md"
  plain commit -qam "Main"
  plain merge -q --no-commit side || true
  tool_event PreToolUse sess-me docs/both.md
  printf 'c\nmain\nside\n' > "$REPO/docs/both.md"
  tool_event PostToolUse sess-me docs/both.md
  plain add docs/both.md
  run commit_as sess-me commit -qm "Merge side"
  [ "$status" -eq 0 ]
}

@test "during a merge another session's change to an auto-merged or branch-only file is refused" {
  plain() { git -C "$REPO" -c core.hooksPath=/dev/null "$@"; }
  printf 'one\n' > "$REPO/config.json"
  plain add config.json
  plain commit -qm "Config"
  plain checkout -q -b side
  printf 'one\nside\n' > "$REPO/config.json"
  plain commit -qam "Side"
  plain checkout -q main
  printf 'main only\n' >> "$REPO/theirs.md"
  plain commit -qam "Main"
  plain merge -q --no-commit side
  edit_as sess-other config.json
  edit_as sess-other theirs.md
  plain add config.json theirs.md
  run commit_as sess-me commit -qm "Merge side"
  [ "$status" -ne 0 ]
  [[ "$output" == *"config.json"* ]] || false
  [[ "$output" == *"theirs.md"* ]] || false
}

@test "deliberately taken-over content passes with the bypass" {
  printf 'x\n' >> "$REPO/theirs.md"
  git -C "$REPO" add theirs.md
  run env DIBS_ALLOW_FOREIGN_COMMIT=1 CLAUDE_CODE_SESSION_ID=sess-me git -C "$REPO" commit -qm "Adopted"
  [ "$status" -eq 0 ]
}

@test "a hanging check lets the commit through within its budget" {
  printf 'setTimeout(() => {}, 10000);\n' > "$BATS_TEST_TMPDIR/hang.mjs"
  export DIBS_EXCLUDED_COMMIT_MODULE="$BATS_TEST_TMPDIR/hang.mjs"
  printf 'x\n' >> "$REPO/theirs.md"
  git -C "$REPO" add theirs.md
  local start=$SECONDS
  run commit_as sess-me commit -qm "Hang"
  [ "$status" -eq 0 ]
  [ $((SECONDS - start)) -lt 5 ]
}

@test "a crashing or missing check lets the commit through" {
  printf 'throw new Error("boom");\n' > "$BATS_TEST_TMPDIR/crash.mjs"
  export DIBS_EXCLUDED_COMMIT_MODULE="$BATS_TEST_TMPDIR/crash.mjs"
  printf 'x\n' >> "$REPO/theirs.md"
  git -C "$REPO" add theirs.md
  run commit_as sess-me commit -qm "Crash"
  [ "$status" -eq 0 ]
  export DIBS_EXCLUDED_COMMIT_MODULE="$BATS_TEST_TMPDIR/missing.mjs"
  printf 'y\n' >> "$REPO/theirs.md"
  git -C "$REPO" add theirs.md
  run commit_as sess-me commit -qm "Missing"
  [ "$status" -eq 0 ]
}

@test "a corrupt registration counts as no ownership, not as a crash" {
  edit_as sess-me mine.md
  find "$LAICLUSE_HOME/dibs/excluded-commits/own" -name '*.json' -exec sh -c 'printf "{broken" > "$1"' _ {} \;
  git -C "$REPO" add mine.md
  run commit_as sess-me commit -qm "Mine"
  [ "$status" -ne 0 ]
}

@test "the early Bash gate refuses only the obvious sweeps" {
  run bash_gate "git add -A"
  [ "$status" -eq 2 ]
  run bash_gate "git commit -am x"
  [ "$status" -eq 2 ]
  run bash_gate "git add mine.md"
  [ "$status" -eq 0 ]
  run bash_gate "git add -u -- mine.md"
  [ "$status" -eq 0 ]
}

@test "a revert followed by another session's edit does not let an old registration take it over" {
  edit_as sess-a mine.md "version b"
  commit_as sess-a commit -qm "B" --only -- mine.md
  git -C "$REPO" revert --no-edit HEAD >/dev/null
  edit_as sess-b mine.md "version b"
  edit_as sess-a mine.md "one more line"
  run commit_as sess-a commit -qm "Mine" --only -- mine.md
  [ "$status" -ne 0 ]
}

@test "without a tool id a call confirms only the files it named" {
  jq -nc --arg cwd "$REPO" --arg f "$REPO/theirs.md" \
    '{hook_event_name:"PreToolUse", tool_name:"Edit", cwd:$cwd, session_id:"sess-me", tool_input:{file_path:$f, old_string:"x", new_string:"y"}}' | bash "$HOOK"
  printf 'other\n' >> "$REPO/theirs.md"
  edit_as sess-me mine.md
  run commit_as sess-me commit -qm "Theirs" --only -- theirs.md
  [ "$status" -ne 0 ]
  run commit_as sess-me commit -qm "Mine" --only -- mine.md
  [ "$status" -eq 0 ]
}

@test "the first commit of a new excluded repository passes for the session's own file" {
  local fresh="$HOME/fresh"
  mkdir -p "$fresh"
  git -C "$fresh" init -q -b main
  git -C "$fresh" config init.defaultBranch main
  git -C "$fresh" config codingAgent.git.branchPolicy trunk
  git -C "$fresh" config core.hooksPath "$HOOKS"
  fresh="$(cd "$fresh" && pwd -P)"
  printf '%s\n' "$fresh" >> "$LAICLUSE_HOME/dibs/excludes"
  jq -nc --arg cwd "$fresh" --arg f "$fresh/first.md" \
    '{hook_event_name:"PreToolUse", tool_name:"Write", cwd:$cwd, session_id:"sess-me", tool_input:{file_path:$f, content:"x"}}' | bash "$HOOK"
  printf 'first\n' > "$fresh/first.md"
  jq -nc --arg cwd "$fresh" --arg f "$fresh/first.md" \
    '{hook_event_name:"PostToolUse", tool_name:"Write", cwd:$cwd, session_id:"sess-me", tool_input:{file_path:$f, content:"x"}}' | bash "$HOOK"
  git -C "$fresh" add first.md
  run env CLAUDE_CODE_SESSION_ID=sess-me git -C "$fresh" -c user.name=Test -c user.email=test@example.invalid commit -qm "First"
  [ "$status" -eq 0 ]
}

@test "a write by another session between this session's write and its confirmation makes the file mixed" {
  tool_event PreToolUse sess-me mine.md
  printf 'mine\n' >> "$REPO/mine.md"
  tool_event PreToolUse sess-other mine.md
  printf 'theirs\n' >> "$REPO/mine.md"
  tool_event PostToolUse sess-me mine.md
  tool_event PostToolUse sess-other mine.md
  run commit_as sess-me commit -qm "Mine" --only -- mine.md
  [ "$status" -ne 0 ]
}

@test "with core.fileMode off another session's staged mode change is still foreign" {
  git -C "$REPO" config core.fileMode false
  edit_as sess-me mine.md
  git -C "$REPO" add mine.md
  git -C "$REPO" update-index --chmod=+x mine.md
  run commit_as sess-me commit -qm "Mine"
  [ "$status" -ne 0 ]
}

@test "a file whose name starts with two dots is registered" {
  edit_as sess-me ..config
  git -C "$REPO" add ..config
  run commit_as sess-me commit -qm "Config"
  [ "$status" -eq 0 ]
}

@test "with core.fileMode off a chmod staged during this session's edit stays foreign" {
  git -C "$REPO" config core.fileMode false
  tool_event PreToolUse sess-me mine.md
  printf 'mine\n' >> "$REPO/mine.md"
  git -C "$REPO" update-index --chmod=+x mine.md
  tool_event PostToolUse sess-me mine.md
  git -C "$REPO" add mine.md
  run commit_as sess-me commit -qm "Mine"
  [ "$status" -ne 0 ]
}

@test "two confirmations of the same file at once both end mixed" {
  tool_event PreToolUse sess-me mine.md
  tool_event PreToolUse sess-other mine.md
  printf 'both\n' >> "$REPO/mine.md"
  tool_event PostToolUse sess-me mine.md &
  tool_event PostToolUse sess-other mine.md &
  wait
  run commit_as sess-me commit -qm "Mine" --only -- mine.md
  [ "$status" -ne 0 ]
  run commit_as sess-other commit -qm "Theirs" --only -- mine.md
  [ "$status" -ne 0 ]
}

@test "literal pathspecs are not mistaken for globs by the early gate" {
  run bash_gate "git --literal-pathspecs add -- 'pages/[id].ts'"
  [ "$status" -eq 0 ]
  run bash_gate "git add -- 'pages/*.ts'"
  [ "$status" -eq 2 ]
}

@test "a session that confirms first still sees another session's open write" {
  tool_event PreToolUse sess-a mine.md
  printf 'a\n' >> "$REPO/mine.md"
  tool_event PreToolUse sess-b mine.md
  printf 'b\n' >> "$REPO/mine.md"
  tool_event PostToolUse sess-b mine.md
  tool_event PostToolUse sess-a mine.md
  run commit_as sess-b commit -qm "B" --only -- mine.md
  [ "$status" -ne 0 ]
  run commit_as sess-a commit -qm "A" --only -- mine.md
  [ "$status" -ne 0 ]
}

@test "with core.fileMode off a new file does not take over a chmod staged by another session" {
  git -C "$REPO" config core.fileMode false
  tool_event PreToolUse sess-me new.md
  printf 'new\n' > "$REPO/new.md"
  git -C "$REPO" add new.md
  git -C "$REPO" update-index --chmod=+x new.md
  tool_event PostToolUse sess-me new.md
  run commit_as sess-me commit -qm "New"
  [ "$status" -ne 0 ]
}

@test "an inherited literal pathspec setting is honoured by the early gate" {
  GIT_LITERAL_PATHSPECS=1 run bash_gate "git add -- 'pages/[id].ts'"
  [ "$status" -eq 0 ]
}

@test "with core.fileMode off a regular file is never recorded as a symlink" {
  git -C "$REPO" config core.fileMode false
  ln -s target.md "$REPO/link.md"
  git -C "$REPO" add link.md
  rm "$REPO/link.md"
  tool_event PreToolUse sess-me link.md
  printf 'target.md' > "$REPO/link.md"
  tool_event PostToolUse sess-me link.md
  run commit_as sess-me commit -qm "Link"
  [ "$status" -ne 0 ]
}

@test "an explicit literal pathspec off overrides an inherited on" {
  GIT_LITERAL_PATHSPECS=1 run bash_gate "GIT_LITERAL_PATHSPECS=0 git add -- '*.ts'"
  [ "$status" -eq 2 ]
}

@test "the early gate lets literal magic, commit previews and a symlink to a directory through" {
  mkdir -p "$REPO/real"
  ln -s real "$REPO/link"
  run bash_gate "git add -- ':(literal)pages/[id].ts'"
  [ "$status" -eq 0 ]
  run bash_gate "git commit --short -a"
  [ "$status" -eq 0 ]
  run bash_gate "git add -- link"
  [ "$status" -eq 0 ]
}

@test "an own symlink to a directory commits" {
  mkdir -p "$REPO/real"
  printf 'x\n' > "$REPO/real/f.md"
  git -C "$REPO" add real/f.md
  git -C "$REPO" -c core.hooksPath=/dev/null commit -qm real
  tool_event PreToolUse sess-me link
  ln -s real "$REPO/link"
  tool_event PostToolUse sess-me link
  git -C "$REPO" add link
  run commit_as sess-me commit -qm "Link"
  [ "$status" -eq 0 ]
}

@test "moving another session's new file to a new name does not make its content this session's own" {
  tool_event PreToolUse sess-a concept.md
  printf 'concept by a\n' > "$REPO/concept.md"
  tool_event PostToolUse sess-a concept.md
  tool_event PreToolUse sess-b handleiding.md
  mv "$REPO/concept.md" "$REPO/handleiding.md"
  tool_event PostToolUse sess-b handleiding.md
  git -C "$REPO" add -- handleiding.md
  run commit_as sess-b commit -qm "Manual"
  [ "$status" -ne 0 ]
}

@test "replacing a tracked file with another session's new content does not make it own" {
  tool_event PreToolUse sess-a concept.md
  printf 'concept by a\n' > "$REPO/concept.md"
  tool_event PostToolUse sess-a concept.md
  tool_event PreToolUse sess-b theirs.md
  mv "$REPO/concept.md" "$REPO/theirs.md"
  tool_event PostToolUse sess-b theirs.md
  git -C "$REPO" add -- theirs.md
  run commit_as sess-b commit -qm "Replace"
  [ "$status" -ne 0 ]
}

@test "a very large staged diff with foreign files is still refused" {
  mkdir -p "$REPO/gen"
  for i in $(seq 1 10000); do printf '%s\n' "$i" > "$REPO/gen/file-with-a-fairly-long-name-to-grow-the-index-output-$i.md"; done
  git -C "$REPO" add gen
  run commit_as sess-me commit -qm "Generated"
  [ "$status" -ne 0 ]
  [[ "$output" == *"and more"* ]] || false
}

@test "rebase --continue, which skips the pre-commit hook, is checked by the early gate" {
  plain() { git -C "$REPO" -c core.hooksPath=/dev/null "$@"; }
  plain checkout -q -b topic
  printf 'topic\n' >> "$REPO/docs/both.md"
  plain commit -qam "Topic"
  plain checkout -q main
  printf 'main\n' >> "$REPO/docs/both.md"
  plain commit -qam "Main"
  plain checkout -q topic
  plain rebase -q main >/dev/null 2>&1 || true
  tool_event PreToolUse sess-me docs/both.md
  printf 'c\nmain\ntopic\n' > "$REPO/docs/both.md"
  tool_event PostToolUse sess-me docs/both.md
  plain add docs/both.md
  run bash_gate "git rebase --continue"
  [ "$status" -eq 0 ]
  edit_as sess-other theirs.md
  plain add theirs.md
  run bash_gate "git rebase --continue"
  [ "$status" -eq 2 ]
  [[ "$output" == *"theirs.md"* ]] || false
}

@test "an unrelated-histories merge still checks another session's loose file" {
  plain() { git -C "$REPO" -c core.hooksPath=/dev/null "$@"; }
  plain checkout -q --orphan other
  plain rm -rq --cached .
  printf 'imported\n' > "$REPO/imported.md"
  plain add imported.md
  plain commit -qm "Import"
  plain checkout -q -f main
  plain merge -q --no-commit --allow-unrelated-histories other
  edit_as sess-other theirs.md
  plain add theirs.md
  run commit_as sess-me commit -qm "Merge import"
  [ "$status" -ne 0 ]
  [[ "$output" == *"theirs.md"* ]] || false
  [[ "$output" != *"imported.md"* ]] || false
}

@test "during a merge another session's edit of an auto-merged file stays mixed after this session edits it too" {
  plain() { git -C "$REPO" -c core.hooksPath=/dev/null "$@"; }
  printf 'one\n' > "$REPO/config.json"
  plain add config.json
  plain commit -qm "Config"
  plain checkout -q -b side
  printf 'one\nside\n' > "$REPO/config.json"
  plain commit -qam "Side"
  plain checkout -q main
  printf 'main\n' >> "$REPO/theirs.md"
  plain commit -qam "Main"
  plain merge -q --no-commit side
  edit_as sess-other config.json
  edit_as sess-me config.json
  plain add config.json
  run commit_as sess-me commit -qm "Merge side"
  [ "$status" -ne 0 ]
  [[ "$output" == *"config.json"* ]] || false
}

@test "two sessions resolving conflicts in the same file each stay mixed" {
  plain() { git -C "$REPO" -c core.hooksPath=/dev/null "$@"; }
  plain checkout -q -b side
  printf 'side\n' >> "$REPO/docs/both.md"
  plain commit -qam "Side"
  plain checkout -q main
  printf 'main\n' >> "$REPO/docs/both.md"
  plain commit -qam "Main"
  plain merge -q --no-commit side || true
  tool_event PreToolUse sess-a docs/both.md
  printf 'c\nmain\n=======\nside\n' > "$REPO/docs/both.md"
  tool_event PostToolUse sess-a docs/both.md
  tool_event PreToolUse sess-b docs/both.md
  printf 'c\nmain\nside\n' > "$REPO/docs/both.md"
  tool_event PostToolUse sess-b docs/both.md
  plain add docs/both.md
  run commit_as sess-b commit -qm "Merge side"
  [ "$status" -ne 0 ]
}

@test "moving a file that holds another session's line and editing it in the same call stays mixed" {
  tool_event PreToolUse sess-b draft.md
  printf 'b wrote this\n' > "$REPO/draft.md"
  tool_event PostToolUse sess-b draft.md
  edit_as sess-a draft.md "a added this"
  jq -nc --arg cwd "$REPO" \
    '{hook_event_name:"PreToolUse", tool_name:"apply_patch", cwd:$cwd, session_id:"sess-b", tool_use_id:"mv-1", tool_input:{patch:"*** Begin Patch\n*** Update File: draft.md\n*** Move to: guide.md\n@@\n-b wrote this\n+b wrote this, edited\n*** End Patch"}}' | bash "$HOOK"
  { printf 'b wrote this, edited\n'; printf 'a added this\n'; } > "$REPO/guide.md"
  rm "$REPO/draft.md"
  jq -nc --arg cwd "$REPO" \
    '{hook_event_name:"PostToolUse", tool_name:"apply_patch", cwd:$cwd, session_id:"sess-b", tool_use_id:"mv-1", tool_input:{patch:"*** Begin Patch\n*** Update File: draft.md\n*** Move to: guide.md\n*** End Patch"}}' | bash "$HOOK"
  git -C "$REPO" add -- guide.md
  run commit_as sess-b commit -qm "Guide"
  [ "$status" -ne 0 ]
}

@test "moving a wholly own new file in one call stays own" {
  tool_event PreToolUse sess-b draft.md
  printf 'b wrote this\n' > "$REPO/draft.md"
  tool_event PostToolUse sess-b draft.md
  jq -nc --arg cwd "$REPO" \
    '{hook_event_name:"PreToolUse", tool_name:"apply_patch", cwd:$cwd, session_id:"sess-b", tool_use_id:"mv-2", tool_input:{patch:"*** Begin Patch\n*** Update File: draft.md\n*** Move to: guide.md\n*** End Patch"}}' | bash "$HOOK"
  printf 'b wrote this, edited\n' > "$REPO/guide.md"
  rm "$REPO/draft.md"
  jq -nc --arg cwd "$REPO" \
    '{hook_event_name:"PostToolUse", tool_name:"apply_patch", cwd:$cwd, session_id:"sess-b", tool_use_id:"mv-2", tool_input:{patch:"*** Begin Patch\n*** Update File: draft.md\n*** Move to: guide.md\n*** End Patch"}}' | bash "$HOOK"
  git -C "$REPO" add -- guide.md
  run commit_as sess-b commit -qm "Guide"
  [ "$status" -eq 0 ]
}
