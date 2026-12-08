#!/bin/bash
# allow-comment: load-bearing contract. dibs occupancy enforcement gates the write-output at PreToolUse: a file edit (Edit/Write/MultiEdit/apply_patch) always, and a Bash command that occ_bash_mutates classifies as writing. Write targets resolve from the tool call's own workdir. When Codex omits that workdir, an existing claim or explicit exclusion lets normal target analysis use the conversation directory as its fallback basis; without either, ambiguous Bash mutations remain refused and Dibs never claims the conversation directory silently. Several agents may read and think in the same directory; dibs only arbitrates who writes. A claim needs a work description the agent composes (from DIBS_DESCRIPTION); a write with no administered dibs is hard-denied telling the agent to run `dibs claim <dir> --description ...`, and a write into a directory a DIFFERENT live session holds is hard-denied with the holder. Read-only work passes untouched. A lock lasts as long as the session that took it: it is released by SessionEnd, by an explicit undibs, or by dibs pid-liveness once the holding process is gone. Deliberately NOT at the end of a turn. Reading intent out of the assistant's closing prose was tried and reverted: the marker set it recognised (a trailing ?, ？ or 🚧) never matched the house convention of opening a closing line with 🏁 or 🚦, so every turn silently swept every lock the session held and the directory read as free to the next agent. A lock that outlives its usefulness costs one undibs; a lock that vanishes mid-work costs a collision nobody sees coming. No lock logic lives here; every verb shells out to this plugin's own dibs CLI, and the gate fails open on infra faults (missing dibs binary, unresolvable dir) so a broken lock never blocks. Opt out per session with DIBS_OCCUPANCY=off.

OCC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# allow-comment: load-bearing. Share one holder-pid walk with the undibs skill so claim and release agree on the recorded pid.
. "$OCC_DIR/bin/holder-pid.sh"

occ_event()   { jq -r '.hook_event_name // empty' <<< "$1" 2>/dev/null; }
occ_tool()    { jq -r '.tool_name // empty' <<< "$1" 2>/dev/null; }
occ_session() {
  local resolved
  resolved="$(occ_field session)"
  [ -n "$resolved" ] && { printf '%s\n' "$resolved"; return 0; }
  jq -r '.session_id // .sessionId // empty' <<< "$1" 2>/dev/null
}

occ_cwd() {
  local c
  c=$(jq -r '.cwd // empty' <<< "$1" 2>/dev/null)
  [ -n "$c" ] && [ -d "$c" ] && printf '%s\n' "$c"
}

occ_tool_workdir() {
  local input="$1" workdir base
  workdir=$(jq -r '.tool_input.workdir // .tool_input.cwd // empty' <<< "$input" 2>/dev/null)
  if [ -z "$workdir" ]; then
    occ_cwd "$input"
    return
  fi
  case "$workdir" in
    /*) ;;
    *)
      base="$(occ_cwd "$input")"
      [ -n "$base" ] || return 1
      workdir="$base/$workdir"
      ;;
  esac
  [ -d "$workdir" ] && (cd "$workdir" && pwd -P)
}

occ_abs_path() {
  local input="$1" path="$2" cwd
  [ -n "$path" ] || return 1
  case "$path" in
    /*) printf '%s\n' "$path" ;;
    "~/"*) printf '%s\n' "$HOME/${path#"~/"}" ;;
    "~") printf '%s\n' "$HOME" ;;
    *)
      cwd="$(occ_tool_workdir "$input")"
      [ -n "$cwd" ] || return 1
      printf '%s/%s\n' "$cwd" "$path"
      ;;
  esac
}

occ_existing_dir_for_path() {
  local path="$1" dir
  [ -n "$path" ] || return 1
  if [ -d "$path" ]; then
    dir="$path"
  else
    dir="$(dirname "$path")"
  fi
  while [ -n "$dir" ] && [ ! -d "$dir" ] && [ "$dir" != "/" ]; do
    dir="$(dirname "$dir")"
  done
  [ -d "$dir" ] && printf '%s\n' "$dir"
}

occ_git_root_for_dir() {
  local dir="$1" root
  root="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || root=""
  if [ -n "$root" ] && [ -d "$root" ]; then
    (cd "$root" && pwd -P)
  else
    (cd "$dir" && pwd -P)
  fi
}

occ_target_dir_for_path() {
  local input="$1" path="$2" abs dir root
  abs="$(occ_abs_path "$input" "$path")" || return 1
  dir="$(occ_existing_dir_for_path "$abs")" || return 1
  root="$(occ_git_root_for_dir "$dir")" || return 1
  # allow-comment: load-bearing. The filesystem root is never a working tree. Outside a git repo, bogus path tokens scraped from heredoc/inline command content (e.g. "/w:p" from "</w:p>") walk up to "/" and would otherwise be claimed, colliding with any session that legitimately holds "/". Keep occupancy at real directory level.
  [ "$root" = "/" ] && return 1
  printf '%s\n' "$root"
}

occ_json_tool_paths() {
  jq -r '
    [
      .tool_input.file_path?,
      .tool_input.filePath?,
      .tool_input.path?,
      .tool_input.files[]?.path?
    ]
    | .[]
    | select(type == "string" and length > 0)
  ' <<< "$1" 2>/dev/null
}

occ_patch_paths() {
  local patch
  patch="$(jq -r '
    (
      if (.tool_input? | type) == "string" then .tool_input
      else (.tool_input.patch? // .tool_input.input? // .tool_input.content? // .tool_input.command? // empty)
      end
    )
    | select(type == "string")
  ' <<< "$1" 2>/dev/null)"
  [ -n "$patch" ] || return 0
  printf '%s\n' "$patch" | awk '
    /^\*\*\* (Add|Update|Delete) File: / {
      sub(/^\*\*\* (Add|Update|Delete) File: /, "")
      print
      next
    }
    /^\*\*\* Move to: / {
      sub(/^\*\*\* Move to: /, "")
      print
      next
    }
  '
}

occ_bash_command() {
	jq -r '.tool_input.command // empty' <<< "$1" 2>/dev/null
}

occ_bash_write_targets() {
	local command="$1" cwd="$2" parser="$OCC_DIR/bin/bash-write-targets"
	shift 2
	if [ "$#" -eq 0 ] && [ "${OCC_TARGETS_FOR:-}" = "$cwd"$'\n'"$command" ]; then
		[ -n "$OCC_TARGETS" ] && printf '%s\n' "$OCC_TARGETS"
		return 0
	fi
	local machine_parser="${LAICLUSE_HOME:-$HOME/.laicluse}/dibs/runtime/bash-write-targets"
	[ -x "$machine_parser" ] && parser="$machine_parser"
	[ -f "$parser" ] || return 1
	command -v node >/dev/null 2>&1 || return 1
	printf '%s' "$command" | node "$parser" "$cwd" "$@" 2>/dev/null
}

occ_bash_mutates() {
	local command="$1" cwd="$2"
	[ -n "$command" ] || return 1
	[ -n "$cwd" ] || cwd="$(pwd -P)"
	[ -n "$(occ_bash_write_targets "$command" "$cwd")" ]
}

occ_write_paths() {
  local input="$1" cwd
  case "$(occ_tool "$input")" in
    Bash)
      cwd="$(occ_tool_workdir "$input")"
      [ -n "$cwd" ] && occ_bash_write_targets "$(occ_bash_command "$input")" "$cwd"
      ;;
    *)
      occ_json_tool_paths "$input"
      [ "$(occ_tool "$input")" = "apply_patch" ] && occ_patch_paths "$input"
      ;;
  esac
}

occ_gate_dirs() {
  local input="$1" path
  occ_write_paths "$input" | while IFS= read -r path; do
    occ_target_dir_for_path "$input" "$path" || true
  done | awk 'NF && !seen[$0]++ { print }'
}

occ_dibs_bin() {
  if [ -n "${DIBS_BIN:-}" ] && [ -e "$DIBS_BIN" ]; then printf '%s\n' "$DIBS_BIN"; return 0; fi
  local machine_runtime="${LAICLUSE_HOME:-$HOME/.laicluse}/dibs/runtime/dibs"
  if [ -x "$machine_runtime" ]; then printf '%s\n' "$machine_runtime"; return 0; fi
  if [ -e "$OCC_DIR/bin/dibs" ]; then printf '%s\n' "$OCC_DIR/bin/dibs"; return 0; fi
  if [ -n "${CLAUDE_PLUGIN_ROOT:-}" ] && [ -e "$CLAUDE_PLUGIN_ROOT/bin/dibs" ]; then printf '%s\n' "$CLAUDE_PLUGIN_ROOT/bin/dibs"; return 0; fi
  if command -v codex >/dev/null 2>&1; then
    local r
    r=$(codex plugin list 2>/dev/null | awk '$1 == "dibs@laicluse-agent-fieldkit" { print $NF; found=1; exit } END { exit found ? 0 : 1 }')
    [ -n "$r" ] && [ -e "$r/bin/dibs" ] && { printf '%s\n' "$r/bin/dibs"; return 0; }
  fi
  return 1
}

# allow-comment: load-bearing. Codex sets PLUGIN_ROOT (and CLAUDE_PLUGIN_ROOT too, for Claude-format hook compat); Claude sets only CLAUDE_PLUGIN_ROOT. So PLUGIN_ROOT presence is the codex signal and must be checked first, otherwise a codex launched under a Claude session mislabels itself claude. DIBS_AGENT overrides for any host.
occ_agent_label() {
  if [ -n "${DIBS_AGENT:-}" ]; then printf '%s\n' "$DIBS_AGENT"; return 0; fi
  if [ -n "${PLUGIN_ROOT:-}" ]; then printf 'codex\n'; return 0; fi
  if [ -n "${CLAUDE_PLUGIN_ROOT:-}" ]; then printf 'claude\n'; return 0; fi
  printf 'agent\n'
}

occ_owner() {
  local input="$1" agent sid resolved
  resolved="$(occ_field owner)"
  [ -n "$resolved" ] && { printf '%s\n' "$resolved"; return 0; }
  if [ -n "${DIBS_OWNER:-}" ]; then printf '%s\n' "$DIBS_OWNER"; return 0; fi
  agent="$(occ_agent_label)"
  sid="$(occ_session "$input")"
  if [ "$agent" = "codex" ]; then
    if [ -n "${CMUX_TAB_ID:-}" ]; then printf '%s\n' "$CMUX_TAB_ID"; return 0; fi
    if [ -n "${CMUX_WORKSPACE_ID:-}" ]; then printf '%s\n' "$CMUX_WORKSPACE_ID"; return 0; fi
    if [ -n "${CODEX_THREAD_ID:-}" ]; then printf '%s\n' "$CODEX_THREAD_ID"; return 0; fi
  fi
  [ -n "$sid" ] && printf '%s\n' "$sid"
}

# allow-comment: load-bearing. The description is the agent's OWN one-line answer to "what am I doing in this directory", set in DIBS_DESCRIPTION. Never derive it from the git branch (wrong on the default branch, absent outside a repo) or the cmux title (host dependency); the claiming agent composes it. When it is unset the claim carries no description, dibs refuses the anonymous lock, and occ_gate fails open (no lock) rather than inventing a label.
occ_description() {
  [ -n "${DIBS_DESCRIPTION:-}" ] && printf '%s\n' "$DIBS_DESCRIPTION"
}

occ_legacy_codex_reclaim() {
  local input="$1"
  [ "$(occ_agent_label)" = "codex" ] || return 1
  [ -n "$(occ_owner "$input")" ] || return 1
  [ "$(occ_event "$input")" = "PreToolUse" ] || return 1
}

# allow-comment: load-bearing WHY. Record the long-lived agent process, never the ephemeral hook shell. The walk lives in bin/holder-pid.sh (shared with the undibs skill); occ_holder_pid keeps the hook-local name and contract. Nearest, not topmost: a codex nested in a Claude session must resolve to the codex, not climb past it to the Claude pid that already holds the lock.
occ_holder_pid() { dibs_holder_pid "$@"; }

occ_holder_line() {
  jq -r 'if .holder then "held by \(.holder.agent) (pid \(.holder.pid)) on \(.holder.hostname) since \(.holder.acquiredAt)" + (if .holder.description then "; work: \(.holder.description)" else "" end) + (if .worktreeActivity.lastModifiedAt then "; latest dirty-file change \(.worktreeActivity.relativeAge) at \(.worktreeActivity.lastModifiedAt)" else "" end) else "another live agent holds this directory" end' 2>/dev/null
}

occ_refusal_suggestion() {
  jq -r '.suggestion // "Create a separate git worktree on a new branch (for example with bonsai:bonsai, or plain git worktree if you do not have it), then claim that worktree path."' 2>/dev/null
}

occ_abs_existing_dir() {
	local path="$1" base
	[ -n "$path" ] || return 1
	case "$path" in
		/*) ;;
		*) path="$(pwd -P)/$path" ;;
	esac
	[ -d "$path" ] && { (cd "$path" && pwd -P); return 0; }
	base="$(dirname "$path")"
	[ -d "$base" ] && (cd "$base" && pwd -P)
}

occ_is_linked_worktree_root() {
	local root="$1" git_dir common_dir git_abs common_abs
	git_dir="$(git -C "$root" rev-parse --git-dir 2>/dev/null)" || return 1
	common_dir="$(git -C "$root" rev-parse --git-common-dir 2>/dev/null)" || return 1
	case "$git_dir" in /*) ;; *) git_dir="$root/$git_dir" ;; esac
	case "$common_dir" in /*) ;; *) common_dir="$root/$common_dir" ;; esac
	git_abs="$(occ_abs_existing_dir "$git_dir")" || return 1
	common_abs="$(occ_abs_existing_dir "$common_dir")" || return 1
	[ "$git_abs" != "$common_abs" ]
}

occ_requires_linked_worktree() {
	local dir="$1" required policy config_status
	git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || return 1
	required="$(git -C "$dir" config --local --bool --get laicluse.requireWorktree 2>/dev/null)"
	config_status=$?
	if [ "$config_status" -gt 1 ]; then
		printf '[dibs/branch-policy] Invalid local laicluse.requireWorktree boolean.\n' >&2
		exit 2
	fi
	policy="$(git -C "$dir" config --local --get codingAgent.git.branchPolicy 2>/dev/null || true)"
	case "$policy" in
		""|feature|trunk|worktree|current|default) ;;
		*) printf '[dibs/branch-policy] Invalid local codingAgent.git.branchPolicy; use feature, trunk or worktree.\n' >&2; exit 2 ;;
	esac
	[ "$required" = "true" ] || [ "$policy" = "worktree" ] || return 1
	occ_is_linked_worktree_root "$dir" && return 1
	return 0
}

occ_enforce_worktree_requirement() {
	local dir="$1" input="${2:-}" remaining integration_state=false allow_commit=false
	occ_requires_linked_worktree "$dir" || return 0
	if git -C "$dir" rev-parse --verify --quiet MERGE_HEAD >/dev/null 2>&1; then
		integration_state=true
		allow_commit=true
	elif ! git -C "$dir" rev-parse --verify --quiet HEAD >/dev/null 2>&1 && [ -z "$(git -C "$dir" for-each-ref --format='%(refname)' refs/heads/ 2>/dev/null)" ]; then
		integration_state=true
		allow_commit=true
	elif [ -d "$(git -C "$dir" rev-parse --path-format=absolute --git-path rebase-merge 2>/dev/null)" ] || [ -d "$(git -C "$dir" rev-parse --path-format=absolute --git-path rebase-apply 2>/dev/null)" ]; then
		integration_state=true
	fi
	if [ "$integration_state" = true ] && [ "$(occ_tool "$input")" = "Bash" ]; then
		set -- --exclude-aborts
		[ "$allow_commit" = true ] && set -- "$@" --exclude-git-commits
		if remaining="$(occ_bash_write_targets "$(occ_bash_command "$input")" "$(occ_tool_workdir "$input")" "$@")" && [ -z "$remaining" ]; then
			return 0
		fi
	fi
	printf '[dibs/worktree-required] %s requires linked worktrees through codingAgent.git.branchPolicy=worktree or laicluse.requireWorktree=true; mutating this checkout is blocked. Create or use a linked git worktree, for example with bonsai:bonsai, and retry there. When the operator explicitly asked you to work without a worktree, follow that repository workflow. Only change the configured requirement for an explicitly authorized repository workflow; preserve prior values and restore temporary overrides. For a legacy-only requirement, '\''git config laicluse.requireWorktree false'\'' is sufficient. Dibs occupancy remains active.\n' "$dir" >&2
	exit 2
}

occ_claim_output() {
  local input="$1" dir="${2:-}" dibs pid agent sid owner description
  dibs="$(occ_dibs_bin)" || return 2
  command -v node >/dev/null 2>&1 || return 2
  [ -n "$dir" ] || dir="$(occ_cwd "$input")"
  [ -n "$dir" ] || return 3
  description="$(occ_description)"
  pid="$(occ_holder_pid "${OCC_PPID:-$PPID}")"
  agent="$(occ_agent_label)"
  sid="$(occ_session "$input")"
  owner="$(occ_owner "$input")"
  set -- claim "$dir" --pid "$pid" --agent "$agent" --description "$description"
  [ -n "$sid" ] && set -- "$@" --session "$sid"
  [ -n "$owner" ] && set -- "$@" --owner "$owner"
  occ_legacy_codex_reclaim "$input" && set -- "$@" --legacy-codex-resume
  node "$dibs" "$@" --json 2>&1
}

# allow-comment: load-bearing. Return 0 only when a DIFFERENT live session holds the directory. dibs matches self on exact pid; keying self-recognition on the session id makes a drifted worker pid harmless. An unidentifiable self (no session id) fails open.
occ_refused_by_other() {
  local input="$1" out="$2" state my_sid holder_sid my_owner holder_owner
  state="$(printf '%s' "$out" | jq -r '.state // empty' 2>/dev/null)"
  [ "$state" = "refused" ] || return 1
  my_owner="$(occ_owner "$input")"
  holder_owner="$(printf '%s' "$out" | jq -r '.holder.owner // empty' 2>/dev/null)"
  [ -n "$my_owner" ] && [ "$my_owner" = "$holder_owner" ] && return 1
  my_sid="$(occ_session "$input")"
  [ -n "$my_sid" ] || return 1
  holder_sid="$(printf '%s' "$out" | jq -r '.holder.session // empty' 2>/dev/null)"
  [ "$my_sid" = "$holder_sid" ] && return 1
  return 0
}

# allow-comment: load-bearing WHY. This message is the only place most agents
# allow-comment: ever learn what the description is for, so it carries the bar
# allow-comment: rather than only the syntax. Asking "what you are doing here"
# allow-comment: reliably produced "session work": the activity is the same in
# allow-comment: every directory, so naming it discriminates nothing. Ask for
# allow-comment: the change instead, name the reader and the decision they face,
# allow-comment: and show one description that passes beside one that fails.
# allow-comment: load-bearing. The printed claim carries the identity the gate
# allow-comment: itself claims with. Without --pid the CLI records the shell
# allow-comment: that ran it, which is dead before the next write; the gate then
# allow-comment: sees a stale lock, needs a description it does not have, and
# allow-comment: refuses again. A session id alone does not make a lock self.
occ_block_no_dibs() {
  local dir="$1" input="${2:-}" sid owner binding
  sid="$(occ_session "$input")"
  owner="$(occ_owner "$input")"
  binding=" --pid $(occ_holder_pid "${OCC_PPID:-$PPID}") --agent $(occ_agent_label)"
  [ -n "$sid" ] && binding="$binding --session $sid"
  [ -n "$owner" ] && binding="$binding --owner $owner"
  printf '[dibs/occupancy] %s has no dibs registered for you, so this write is refused. Claim it first, then retry:\n  dibs claim %s%s --description "<the change you are making here>"\nThe description is what someone reads when they find this lock still standing weeks from now and have to decide whether the work finished or died halfway. Name the change, so that question is answerable: "revert the stop-release trigger" or "finish the plugin install" pass; "session work", "coding", "editing files" name an activity that is identical in every directory and tell that reader nothing. Keep the --pid flag: it binds the lock to this agent process, so the lock lives as long as this session; a claim without it belongs to the shell that ran it and is gone before your next write.\n' "$dir" "$dir" "$binding" >&2
}

occ_codex_bash_target_is_ambiguous() {
  local input="$1" command cwd workdir targets
  [ "$(occ_agent_label)" = "codex" ] || return 1
  workdir="$(jq -r '.tool_input.workdir // .tool_input.cwd // empty' <<< "$input" 2>/dev/null)"
  [ -z "$workdir" ] || return 1
  command="$(occ_bash_command "$input")"
  cwd="$(occ_cwd "$input")"
  [ -n "$command" ] && [ -n "$cwd" ] || return 1
  targets="$(occ_bash_write_targets "$command" "$cwd")"
  [ -n "$targets" ] || return 1
  occ_bash_write_targets "$command" "$cwd" --require-explicit >/dev/null 2>&1
  [ "$?" -eq 3 ]
}

# allow-comment: load-bearing. Ownership is decided by the dibs library, never re-derived here. The hook passes the identity it resolved and reads the verdict; a second implementation in bash is how the two came to disagree about who held a directory. The recorded pid stays out of it: it says whether a holder still runs, not whose holder it is.
occ_current_session_can_mutate_dir() {
  local input="$1" dir="$2" dibs out
  dibs="$(occ_dibs_bin)" || return 1
  [ -n "$dir" ] || return 1
  out="$(node "$dibs" check "$dir" --session "$(occ_session "$input")" --owner "$(occ_owner "$input")" --agent "$(occ_agent_label)" --json 2>/dev/null)" || return 1
  case "$(printf '%s' "$out" | jq -r '.state // empty' 2>/dev/null)" in
    excluded) return 0 ;;
    held) ;;
    *) return 1 ;;
  esac
  [ "$(printf '%s' "$out" | jq -r '.self // false' 2>/dev/null)" = "true" ]
}

occ_block_ambiguous_bash_target() {
  local cwd="$1"
  if [ "$(occ_agent_label)" = "codex" ]; then
    jq -nc '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: "Dibs lock required for changes."}}'
    return 0
  fi
  local details
  details="$(printf '[dibs/occupancy] Codex omitted the execution workdir, so Dibs cannot determine this command'\''s mutation target without treating the conversation cwd (%s) as the target. Dibs does not lock process or conversation CWDs. The command is refused; do not administer dibs on the conversation cwd. Make every mutation target explicit (for Git: '\''git -C "<repo>" ...'\'', otherwise use absolute target paths), then retry.' "$cwd")"
  printf '%s\n' "$details" >&2
  return 2
}

# allow-comment: load-bearing. Resolve the host's payload once through the dibs library and cache the fields for this invocation, so every branch below reads the same identity and the same target instead of deriving its own. A host that supplies less then produces one named gap in `missing` rather than a differently-shaped answer per call site.
occ_resolve() {
  local input="$1" dibs
  [ -n "${OCC_RESOLVED:-}" ] && return 0
  dibs="$(occ_dibs_bin)" || return 1
  OCC_RESOLVED="$(printf '%s' "$input" | node "$dibs" resolve 2>/dev/null)" || return 1
  export OCC_RESOLVED
}

occ_field() {
  printf '%s' "${OCC_RESOLVED:-}" | jq -r --arg f "$1" '.[$f] // empty' 2>/dev/null
}

occ_gate() {
  local input="$1" out rc dir dirs
  occ_resolve "$input" || true
  if [ "$(occ_tool "$input")" = "Bash" ] && occ_codex_bash_target_is_ambiguous "$input" && ! occ_current_session_can_mutate_dir "$input" "$(occ_cwd "$input")"; then
    occ_block_ambiguous_bash_target "$(occ_cwd "$input")"
    exit $?
  fi
  dirs="$(occ_gate_dirs "$input")"
  if [ -z "$dirs" ] && [ "$(occ_tool "$input")" != "Bash" ]; then dirs="$(occ_tool_workdir "$input")"; fi
  [ -n "$dirs" ] || return 0
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    occ_enforce_worktree_requirement "$dir" "$input"
    out="$(occ_claim_output "$input" "$dir")"
    rc=$?
    # allow-comment: load-bearing. A cross-session refusal and a missing-description error both exit non-zero, so branch on the payload not rc: a refusal carries state:refused, the description error an error naming "work description".
    case "$rc" in 2 | 3) continue ;; esac
    if occ_refused_by_other "$input" "$out"; then
      printf '[dibs/occupancy] %s; another live agent holds this directory. Before reporting a blockage, compare lock time with now, the latest dirty-file change or Git activity here, and the holder session latest event and workdir. A live PID alone proves no work here. Report these times in the first update; request release for an idle lock. %s Inspect with '\''dibs check %s'\''; never release another live session lock yourself.\n' "$(printf '%s' "$out" | occ_holder_line)" "$(printf '%s' "$out" | occ_refusal_suggestion)" "$dir" >&2
      exit 2
    fi
    if printf '%s' "$out" | grep -q 'work description is required'; then
      occ_block_no_dibs "$dir" "$input"
      exit 2
    fi
    continue
  done <<< "$dirs"
}

# allow-comment: load-bearing. A session can claim more than one directory (occ_gate_dirs keys per git root of each edited file), so a single-dir release at SessionEnd would leak every non-cwd lock until pid-liveness self-heal. Claim and SessionEnd share holder-pid.sh, making that PID the exact sweep boundary; adding broader stable identities would either override the PID under alternative matching or reject older PID-owned locks under conjunctive matching.
occ_release() {
  local input="$1" dibs pid
  dibs="$(occ_dibs_bin)" || return 0
  command -v node >/dev/null 2>&1 || return 0
  pid="$(occ_holder_pid "${OCC_PPID:-$PPID}")"
  set -- release-all --pid "$pid"
  node "$dibs" "$@" >/dev/null 2>&1 || true
}

# allow-comment: load-bearing. A Dibs-excluded repository has no lock, so the commit is where another agent's uncommitted work would leak into this agent's history. bin/excluded-commit.mjs records which files this session changes there (prepare before, confirm after the tool ran); git-discipline's pre-commit asks it whether the index holds anything else. Here the hook only refuses the obvious sweeps early. Everything fails open. Attribution is keyed on the single conversation (Codex thread or host session id), never on the resumable lock owner: two Codex sessions in one cmux workspace share an owner but not their edits.
occ_attribution_key() {
  local input="$1" sid
  if [ -n "${CODEX_THREAD_ID:-}" ]; then printf 'codex:%s\n' "$CODEX_THREAD_ID"; return 0; fi
  sid="$(occ_session "$input")"
  [ -n "$sid" ] && printf 'claude:%s\n' "$sid"
}

occ_tool_id() {
  jq -r '.tool_use_id // .toolUseId // .tool_call_id // .call_id // empty' <<< "$1" 2>/dev/null
}

occ_pending_exists() {
  local key="$1" digest dir
  digest="$(printf '%s' "$key" | shasum -a 256 2>/dev/null | cut -c1-32)"
  [ -n "$digest" ] || return 0
  dir="${LAICLUSE_HOME:-$HOME/.laicluse}/dibs/excluded-commits/pending/$digest"
  [ -d "$dir" ] || return 1
  compgen -G "$dir/*/*.json" >/dev/null
}

occ_excluded_commit() {
  local verb="$1" input="$2" key module="$OCC_DIR/bin/excluded-commit.mjs" out status path abs cwd command tool_id
  if [ "$verb" = confirm ]; then
    compgen -G "${LAICLUSE_HOME:-$HOME/.laicluse}/dibs/excluded-commits/pending/*/*/*.json" >/dev/null || return 0
  fi
  command -v node >/dev/null 2>&1 && [ -f "$module" ] || return 0
  case "$verb" in
    gate)
      command="$(occ_bash_command "$input")"
      [[ "$command" == *git* ]] || return 0
      [[ "$command" =~ (add|stage|commit|--continue) ]] || return 0
      key="$(occ_attribution_key "$input")"
      cwd="$(occ_tool_workdir "$input")"
      out="$(occ_bash_command "$input" | node "$module" gate "$key" "$cwd" 2>/dev/null)"
      status=$?
      if [ "$status" -eq 2 ] && [ -n "$out" ]; then
        printf '%s\n' "$out" >&2
        exit 2
      fi
      ;;
    prepare|confirm)
      if [ "$verb" = prepare ] && [ "$(occ_tool "$input")" = "Bash" ] && [ -z "${OCC_TARGETS:-}" ]; then return 0; fi
      key="$(occ_attribution_key "$input")"
      [ -n "$key" ] || return 0
      tool_id="$(occ_tool_id "$input")"
      if [ "$verb" = confirm ]; then
        occ_pending_exists "$key" || return 0
        if [ -n "$tool_id" ]; then node "$module" confirm "$key" "$tool_id" >/dev/null 2>&1; return 0; fi
      fi
      set --
      while IFS= read -r path; do
        [ -n "$path" ] || continue
        abs="$(occ_abs_path "$input" "$path")" && set -- "$@" "$abs"
      done < <(occ_write_paths "$input")
      if [ "$verb" = confirm ]; then node "$module" confirm "$key" "$tool_id" "$@" >/dev/null 2>&1
      elif [ "$#" -gt 0 ]; then node "$module" prepare "$key" "$tool_id" "$@" >/dev/null 2>&1; fi
      return 0
      ;;
  esac
}

occ_session_scope() {
  local input="$1" event mode cwd command target policy vendor=claude
  [ "${DIBS_SESSION_SCOPE:-on}" = "off" ] && return 0
  mode="${LAICLUSE_HOME:-$HOME/.laicluse}/dibs/session-scope/mode"
  [ -r "$mode" ] || return 0
  command -v node >/dev/null 2>&1 || return 0
  [ -n "${PLUGIN_ROOT:-}" ] && vendor=codex
  event="$(occ_event "$input")"
  if [ "$event" != "PreToolUse" ]; then
    node "$OCC_DIR/bin/session-scope.mjs" "$vendor" "$event" 3< <(printf '%s' "$input") </dev/null
    return
  fi
  read -r policy < "$mode" || true
  case "$policy" in observe|enforce) ;; *) return 0 ;; esac
  {
    if [ "$(occ_tool "$input")" = "Bash" ]; then
      command="$(occ_bash_command "$input")"
      cwd="$(occ_tool_workdir "$input")"
      if [ -n "$cwd" ]; then
        printf '%s' "$command" | node "$OCC_DIR/bin/bash-write-targets" "$cwd" --session-scope 2>/dev/null ||
          printf '\n%s\n' 'session-scope: unresolved shell write targets'
      fi
    else
      occ_write_paths "$input" | while IFS= read -r target; do
        occ_abs_path "$input" "$target" || true
      done
    fi
  } | node "$OCC_DIR/bin/session-scope.mjs" "$vendor" "$event" 3< <(printf '%s' "$input")
}

occ_dispatch() {
  local input="$1"
  case "$(occ_event "$input")" in
    SessionStart|UserPromptSubmit) occ_session_scope "$input" ;;
    SessionEnd)
      occ_session_scope "$input"
      if [ "${DIBS_OCCUPANCY:-on}" != "off" ] && [ -z "${PLUGIN_ROOT:-}" ]; then
        occ_release "$input"
      fi
      ;;
    PreToolUse)
      case "$(occ_tool "$input")" in
        Bash|Edit|Write|MultiEdit|apply_patch)
          occ_session_scope "$input"
          [ "$?" -eq 2 ] && exit 2
          [ "${DIBS_OCCUPANCY:-on}" = "off" ] && return 0
          if [ "$(occ_tool "$input")" = "Bash" ]; then
            local targets_cwd targets_command
            targets_cwd="$(occ_tool_workdir "$input")"
            targets_command="$(occ_bash_command "$input")"
            if [ -n "$targets_cwd" ] && [ -n "$targets_command" ]; then
              OCC_TARGETS="$(occ_bash_write_targets "$targets_command" "$targets_cwd")"
              OCC_TARGETS_FOR="$targets_cwd"$'\n'"$targets_command"
              export OCC_TARGETS OCC_TARGETS_FOR
            fi
          fi
          occ_gate "$input"
          [ "$(occ_tool "$input")" = "Bash" ] && occ_excluded_commit gate "$input"
          occ_excluded_commit prepare "$input"
          ;;
      esac
      ;;
    PostToolUse)
      case "$(occ_tool "$input")" in
        Bash|Edit|Write|MultiEdit|apply_patch)
          [ "${DIBS_OCCUPANCY:-on}" = "off" ] || occ_excluded_commit confirm "$input"
          ;;
      esac
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  OCC_PPID="$PPID"
  occ_dispatch "$(cat)"
  exit 0
fi
