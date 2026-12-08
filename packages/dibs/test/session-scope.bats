#!/usr/bin/env bats

load helpers
bats_require_minimum_version 1.5.0

setup() {
  dibs_clear_ambient_identity
  PACKAGE="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  HOOK="$PACKAGE/hooks/occupancy.sh"
  export DIBS_BIN="$PACKAGE/bin/dibs"
  export CLAUDE_PLUGIN_ROOT="$PACKAGE"
  export DIBS_DESCRIPTION="session scope test"
  export LAICLUSE_HOME="$BATS_TEST_TMPDIR/state"
  SCOPE="$LAICLUSE_HOME/dibs/session-scope"
  mkdir -p "$SCOPE"
  printf 'enforce\n' > "$SCOPE/mode"
  WORKSPACE="$BATS_TEST_TMPDIR/workspace"
  APP="$WORKSPACE/app"
  VAULT="$WORKSPACE/vault"
  git init -q "$APP"
  git init -q "$VAULT"
  mkdir -p "$VAULT/minutes" "$VAULT/operations"
  SID="session-one"
  ROOT="$APP"
  event SessionStart
  [ "$status" -eq 0 ]
  [[ "$output" == *"Session write root"* ]]
}

event() {
  local name="$1" tool="${2:-}" value="${3:-}" workdir="${4:-}"
  jq -nc --arg name "$name" --arg sid "$SID" --arg cwd "$ROOT" \
    --arg tool "$tool" --arg value "$value" --arg workdir "$workdir" \
    '{hook_event_name:$name,session_id:$sid,cwd:$cwd,source:"startup",tool_name:$tool,prompt:$value,
      tool_input:(if $tool == "Edit" then {file_path:$value} else {command:$value} end)
        + (if $workdir == "" then {} else {workdir:$workdir} end)}' > "$BATS_TEST_TMPDIR/input.json"
  run --separate-stderr "$HOOK" < "$BATS_TEST_TMPDIR/input.json"
  if [ "$status" -eq 2 ] && [ -z "$output" ]; then output="$stderr"; fi
}

@test "external reads and writes inside the launch root do not ask" {
  event PreToolUse Bash "git -C '$VAULT' status --short && cat '$VAULT/minutes/meeting.md'"
  [ "$status" -eq 0 ]
  [[ "$output" != *"session-scope"* ]]
  event PreToolUse Edit "$APP/main.txt"
  [ "$status" -eq 0 ]
}

@test "unexpected writes and explicit claims are refused before a lock is taken" {
  event PreToolUse Bash "node '$DIBS_BIN' claim '$VAULT' --description test"
  [ "$status" -eq 2 ]
  [[ "$output" == *"session-scope"* ]]
  event PreToolUse Bash "node '$DIBS_BIN' claim --description 'test' -- '$VAULT'"
  [ "$status" -eq 2 ]
  event PreToolUse Bash "printf x > '$VAULT/minutes/meeting.md'"
  [ "$status" -eq 2 ]
  [[ "$output" == *"session-scope"* ]]
  [ "$(node "$DIBS_BIN" check "$VAULT" --json | jq -r .state)" = "free" ]
}

@test "the code belongs to its session and approves only the blocked targets" {
  node "$DIBS_BIN" exclude "$VAULT" >/dev/null
  event PreToolUse Edit "$VAULT/minutes/meeting.md"
  [ "$status" -eq 2 ]
  code="$(sed -nE 's/.*allow-write ([0-9a-f]{10}).*/\1/p' <<< "$output")"
  [ -n "$code" ]

  SID="session-two"
  event SessionStart
  event UserPromptSubmit "" "allow-write $code"
  event PreToolUse Edit "$VAULT/minutes/meeting.md"
  [ "$status" -eq 2 ]
  event UserPromptSubmit "" "allow-write $VAULT/operations/process.md"
  event PreToolUse Edit "$VAULT/operations/process.md"
  [ "$status" -eq 0 ]

  SID="session-one"
  event UserPromptSubmit "" "yes"
  event PreToolUse Edit "$VAULT/minutes/meeting.md"
  [ "$status" -eq 2 ]
  event UserPromptSubmit "" "allow-write $code"
  [[ "$output" == *"Approved write scope"* ]]
  event UserPromptSubmit "" "Continue with the minutes"
  event PreToolUse Edit "$VAULT/minutes/meeting.md"
  [ "$status" -eq 0 ]
  event PreToolUse Edit "$VAULT/operations/process.md"
  [ "$status" -eq 2 ]
  [ "$(node "$DIBS_BIN" check "$VAULT" --json | jq -r .state)" = "excluded" ]
}

@test "explicit scope in the initial task supports more than one checkout" {
  OTHER="$WORKSPACE/other"
  git init -q "$OTHER"
  event UserPromptSubmit "" "$(printf 'allow-write %s\nallow-write %s\n\nUpdate the shared contract.\n' "$VAULT/minutes" "$OTHER")"
  event PreToolUse Bash "touch '$VAULT/minutes/decision.md' '$OTHER/contract.md'"
  [ "$status" -eq 0 ]
  event PreToolUse Edit "$VAULT/operations/process.md"
  [ "$status" -eq 2 ]
}

@test "workdir changes, symlinks, and compact or resume events never widen launch scope" {
  export PLUGIN_ROOT="$PACKAGE"
  event SessionStart
  event PreToolUse Bash "touch meeting.md" "$VAULT"
  [ "$status" -eq 2 ]
  ln -s "$VAULT" "$APP/reference"
  event PreToolUse Edit "$APP/reference/minutes/meeting.md"
  [ "$status" -eq 2 ]
  ROOT="$VAULT"
  event SessionStart
  event PreToolUse apply_patch "$(printf '*** Begin Patch\n*** Add File: %s/minutes/meeting.md\n+note\n*** End Patch\n' "$VAULT")"
  [ "$status" -eq 2 ]
  [[ "$output" == *"$APP"* ]]
}

@test "a session launched at the repository parent has no implicit checkout authority" {
  SID="parent-session"
  ROOT="$WORKSPACE"
  event SessionStart
  event PreToolUse Edit "$VAULT/minutes/meeting.md"
  [ "$status" -eq 2 ]
}

@test "a registered non-Git vault inside a broad launch folder keeps its own scope" {
  STANDALONE="$WORKSPACE/standalone"
  mkdir "$STANDALONE"
  jq -n --arg vault "$STANDALONE" '{notes:{actions:["new"],roots:{docs:$vault}}}' > "$SCOPE/commands.json"
  SID="parent-session"
  ROOT="$WORKSPACE"
  event SessionStart
  event PreToolUse Edit "$STANDALONE/meeting.md"
  [ "$status" -eq 2 ]

  SID="vault-session"
  ROOT="$STANDALONE"
  event SessionStart
  event PreToolUse Edit "$STANDALONE/meeting.md"
  [ "$status" -eq 0 ]
}

@test "separate linked worktrees in the same repository need their own scope" {
  git -C "$APP" -c user.email=test@example.invalid -c user.name=Test -c core.hooksPath=/dev/null commit --allow-empty -qm init
  WORKTREE="$APP/linked"
  git -C "$APP" worktree add -qb linked "$WORKTREE"
  event PreToolUse Edit "$WORKTREE/contract.md"
  [ "$status" -eq 2 ]
  event UserPromptSubmit "" "allow-write $WORKTREE"
  event PreToolUse Edit "$WORKTREE/contract.md"
  [ "$status" -eq 0 ]
}

@test "declared tool aliases resolve individual named vaults without gating reads" {
  jq -n --arg vault "$VAULT" '{notes:{actions:["new","sync"],targetOption:"--space",roots:{docs:$vault},allWhenUnspecified:["sync"]},
    library:{actions:["move"],roots:{docs:$vault}}}' > "$SCOPE/commands.json"
  event PreToolUse Bash "notes show --space docs 'Design'"
  [ "$status" -eq 0 ]
  event PreToolUse Bash "notes new --help"
  [ "$status" -eq 0 ]
  event PreToolUse Bash "notes new --space docs 'Design'"
  [ "$status" -eq 2 ]
  event PreToolUse Bash "notes new --space=docs 'Design'"
  [ "$status" -eq 2 ]
  event PreToolUse Bash "notes sync"
  [ "$status" -eq 2 ]
  event PreToolUse Bash "library move docs 'Old.md' 'New.md'"
  [ "$status" -eq 2 ]
}

@test "observation emits a would-block result without adding a scope denial" {
  printf 'observe\n' > "$SCOPE/mode"
  export DIBS_OCCUPANCY=off
  event PreToolUse Edit "$VAULT/minutes/meeting.md"
  [ "$status" -eq 0 ]
  [[ "$output" == *"session-scope"* ]]
}

@test "observation output stays valid when Dibs refuses another session's lock" {
  printf 'observe\n' > "$SCOPE/mode"
  node "$DIBS_BIN" claim "$VAULT" --pid "$$" --session other-session --agent claude --description "test holder" >/dev/null
  event PreToolUse Edit "$VAULT/minutes/meeting.md"
  [ "$status" -eq 2 ]
  [ "$(jq -r '.hookSpecificOutput.hookEventName' <<< "$output")" = PreToolUse ]
  [[ "$stderr" == *"[dibs/occupancy]"* ]]
}

@test "a configured mutating command with an unresolved target stops in enforce mode" {
  jq -n --arg vault "$VAULT" '{notes:{actions:["new"],roots:{docs:$vault}}}' > "$SCOPE/commands.json"
  event PreToolUse Bash "notes show unfamiliar 'Design'"
  [ "$status" -eq 0 ]
  event PreToolUse Bash "notes new unfamiliar 'Design'"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Could not resolve"* ]]
  jq -n '{notes:{actions:{}}}' > "$SCOPE/commands.json"
  event PreToolUse Bash "notes new docs 'Design'"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Could not resolve"* ]]
}

@test "unreadable scope mappings do not disrupt ordinary Dibs occupancy" {
  export DIBS_HOLDER_PID=$$
  printf 'off\n' > "$SCOPE/mode"
  printf '{ malformed' > "$SCOPE/commands.json"
  event PreToolUse Bash "touch '$VAULT/meeting.md'"
  [ "$status" -eq 0 ]
  [ "$(node "$DIBS_BIN" check "$VAULT" --json | jq -r .state)" = "held" ]
}

@test "large structured writes still reach the gate through a file descriptor" {
  jq -nc --arg sid "$SID" --arg cwd "$ROOT" --arg target "$VAULT/large.md" \
    '{hook_event_name:"PreToolUse",session_id:$sid,cwd:$cwd,tool_name:"Edit",
      tool_input:{file_path:$target,content:("x"*1100000)}}' > "$BATS_TEST_TMPDIR/input.json"
  run "$HOOK" < "$BATS_TEST_TMPDIR/input.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"session-scope"* ]]
}

@test "ending a session clears grants without changing its launch root on resume" {
  node "$DIBS_BIN" exclude "$VAULT" >/dev/null
  event UserPromptSubmit "" "allow-write $VAULT/minutes"
  event PreToolUse Edit "$VAULT/minutes/meeting.md"
  [ "$status" -eq 0 ]
  event SessionEnd
  ROOT="$VAULT"
  event SessionStart
  event PreToolUse Edit "$VAULT/minutes/meeting.md"
  [ "$status" -eq 2 ]
  [[ "$output" == *"$APP"* ]]
}

@test "generated Codex hook commands run with a plugin path that contains spaces" {
  ADAPTER="$(cd "$PACKAGE/../.." && pwd)/.agents/plugins/generated/dibs"
  export PLUGIN_ROOT="$BATS_TEST_TMPDIR/generated dibs"
  cp -R "$ADAPTER" "$PLUGIN_ROOT"
  unset CLAUDE_PLUGIN_ROOT
  SID="codex-generated"
  hooks="$PLUGIN_ROOT/hooks/hooks.json"
  while IFS= read -r command; do
    /bin/sh -n -c "$command"
  done < <(jq -er '.hooks[][].hooks[].command' "$hooks")
  installer="$(jq -er '.hooks.SessionStart[].hooks[].command | select(contains("/install-runtime.sh"))' "$hooks")"
  startup="$(jq -er '.hooks.SessionStart[].hooks[].command | select(contains("/occupancy.sh"))' "$hooks")"
  denial="$(jq -er '.hooks.PreToolUse[].hooks[].command' "$hooks")"
  jq -nc --arg sid "$SID" --arg cwd "$ROOT" \
    '{hook_event_name:"SessionStart",session_id:$sid,cwd:$cwd,source:"startup"}' > "$BATS_TEST_TMPDIR/input.json"
  run /bin/sh -c "$installer" < "$BATS_TEST_TMPDIR/input.json"
  [ "$status" -eq 0 ]
  [ -x "$LAICLUSE_HOME/dibs/runtime/dibs" ]
  run /bin/sh -c "$startup" < "$BATS_TEST_TMPDIR/input.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Session write root"* ]]
  jq -nc --arg sid "$SID" --arg cwd "$ROOT" --arg target "$VAULT/meeting.md" \
    '{hook_event_name:"PreToolUse",session_id:$sid,cwd:$cwd,tool_name:"Edit",tool_input:{file_path:$target}}' > "$BATS_TEST_TMPDIR/input.json"
  run /bin/sh -c "$denial" < "$BATS_TEST_TMPDIR/input.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"session-scope"* ]]
}
