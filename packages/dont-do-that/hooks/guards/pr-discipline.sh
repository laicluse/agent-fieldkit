#!/bin/bash
# PreToolUse:Bash guard for gh pr create / gh pr edit. allow-comment: hook-header documenting the matchers and the operator escape, same pattern as sibling no-remote-create.sh. Blocks when the title uses a placement-verb dodge (git-discipline Rule 1 vocabulary) or the body carries fixed-section or AI-attribution template signatures (## Summary / ## Test plan headers, generated-with footer, Co-Authored-By trailer with an @anthropic.com email) or reports test runs and open author checks. Also blocks gh pr create / gh pr ready when the head branch sits behind its base, because a pull request is offered against the tip of its base and GitHub reporting MERGEABLE only means 'no conflict', not 'current'. PR-time enforcement closes the gap left by the git-discipline commit-subject and commit-trailers guards, which fire on git commit but never on gh pr create.

guard_pr_discipline() {
  local input="$1"
  local cmd
  cmd=$(jq -r '.tool_input.command // empty' <<< "$input" 2>/dev/null)
  [ -z "$cmd" ] && return 0

  local segment pr_call="" pr_verb=""
  while IFS= read -r segment; do
    if [[ "$segment" =~ ^[[:space:]]*gh[[:space:]]+pr[[:space:]]+(create|edit|ready)([[:space:]]|$) ]]; then
      pr_call="$segment"
      pr_verb="${BASH_REMATCH[1]}"
      break
    fi
  done < <(dd_command_segments "$cmd")
  [ -n "$pr_call" ] || return 0

  # The body text is checked wherever it comes from: inline --body or a file
  # passed with --body-file / -F. The command string alone misses the latter.
  local content="$cmd" body_file
  body_file=$(dd_pr_flag_value "$pr_call" --body-file)
  [ -n "$body_file" ] || body_file=$(dd_pr_flag_value "$pr_call" -F)
  if [ -n "$body_file" ] && [ "$body_file" != "-" ]; then
    body_file="${body_file/#\~/$HOME}"
    if [[ "$body_file" != /* ]]; then
      local base_dir
      base_dir=$(dd_pr_target_dir "$input" "$pr_call")
      [ -n "$base_dir" ] && body_file="$base_dir/$body_file"
    fi
    [ -r "$body_file" ] && content="$cmd"$'\n'"$(cat "$body_file")"
  fi

  local title
  title=$(grep -oE -- "--title[[:space:]]+(\"[^\"]*\"|'[^']*'|[^[:space:]]+)" <<< "$pr_call" \
    | head -1 \
    | sed -E "s/^--title[[:space:]]+//; s/^[\"']//; s/[\"']$//")

  if [ -n "$title" ]; then
    local activity_re='^(Fix|Improve|Update|Change|Refactor|Add|Extract|Move|Remove|Rename|Drop|Create|Clear|Land|Make|Work|Do|Get|Tweak|Surface|Address|Apply|Plant|Place|Pin|Lay|Anchor|Set|Stand|Mount|Install|Ship|Bring|Wire|Hook|Sow|Ground)[[:space:]]'
    shopt -s nocasematch
    if [[ "$title " =~ $activity_re ]]; then
      shopt -u nocasematch
      dd_emit_deny pr-discipline "PR title '${title}' starts with a placement or git-action verb (git-discipline Rule 1 vocabulary). PR titles describe the user-visible capability that exists now, not the placement action that landed it. Rewrite so the title answers 'what can the system do now that it could not before?'."
    fi
    shopt -u nocasematch
  fi

  if grep -qE '##[[:space:]]+(Summary|Test plan)[[:space:]]*$' <<< "$content"; then
    dd_emit_deny pr-discipline "PR body contains '## Summary' or '## Test plan' header. The body should be one or two paragraphs about why the change matters, not a fixed-section template."
  fi

  if grep -qE '(^|[[:space:]])(🤖[[:space:]]+)?Generated with[[:space:]]' <<< "$content"; then
    dd_emit_deny pr-discipline "PR body contains a generated-with footer. That signals AI authorship to the reviewer in a way the operator does not want; remove it."
  fi

  if grep -qE 'Co-Authored-By:[[:space:]]+[^<]*<[^>]*@anthropic\.com>' <<< "$content"; then
    dd_emit_deny pr-discipline "PR body contains a Co-Authored-By trailer with an @anthropic.com email. Remove the trailer; the change is the operator's, not a co-authored work."
  fi

  # allow-comment: an open task-list item in a PR body is work for later; it is done now or becomes a backlog item. Matched at line start only (heredoc bodies keep their newlines, --body strings carry a literal \n, and the opening quote of --body counts as a line start), so a `- [ ]` quoted mid-sentence passes.
  local checkbox
  checkbox=$(grep -oE '(^|\\n|(--body|-b)[=[:space:]]+["'"'"']?)[[:space:]]*([-*+]|[0-9]+[.)])[[:space:]]+\[ \]([[:space:]][^\\]{0,60})?' <<< "$content" | head -1 | sed -E 's/^(\\n|(--body|-b)[=[:space:]]+["'"'"']?)?[[:space:]]*//')
  if [ -n "$checkbox" ]; then
    dd_emit_deny pr-discipline "PR body contains an open task: '${checkbox}'. Complete it, remove the line from the PR and report the outcome in your handoff to the operator, or give it its own backlog item."
  fi

  # allow-comment: a pull request is the proving ground where the author shows the change works before it goes live, not a hand-off to a reviewer. A heading that tells "the reviewer" what to check delegates verification the author owes; nobody else runs it. The only thing a PR asks a person is for knowledge the author lacks, such as a domain fact, and that is a question to a named person, not a checklist. Matched on markdown headings only (inline bodies carry a literal \n before the #), so prose that mentions a reviewer passes.
  local reviewer_heading
  reviewer_heading=$(grep -oiE '(^|\\n)[[:space:]]*#+[[:space:]]+[^\\]*(reviewer|op (moet|te) letten|to (look|watch) (out )?for)[^\\]*' <<< "$content" | head -1 | sed -E 's/^(\\n)?[[:space:]]*#+[[:space:]]+//')
  if [ -n "$reviewer_heading" ]; then
    dd_emit_deny pr-discipline "PR body hands a check to the reviewer under '${reviewer_heading}'. A PR is the proving ground where the author shows the change works; nobody else runs that check. Run each one now and report the outcome in your handoff to the operator, not in the PR. Keep only a question that needs knowledge you lack, addressed to the person who has it. Remove the section."
  fi

  # allow-comment: a test-run report in a PR body tells the reviewer nothing CI does not already show, and an open author check is work the author still owes. The harness PR template asks for one under '## Test plan'; agents rename it to '## Getoetst', '## Controle' or drop the heading. Matched on content, line by line, after turning literal \n from inline --body strings into newlines. Behavior evidence passes: a capture, a measurement table (a test command beside durations, without a pass count) or a '## Reproductie' section. '# pr-test-report-ok' as the last thing on the command line is for a repository whose own instructions require a test report; it passes only this check.
  if ! [[ "$cmd" =~ \#[[:space:]]*pr-test-report-ok[[:space:]]*$ ]]; then
    local report_line verdict heading count rspec run open_nl open_en
    verdict='(groen|green|passed|passes|passing|geslaagd|slaagt)'
    heading='^[[:space:]]*#+[[:space:]]*(test ?plan|tests?|testing|getoetst|getest|controles?|verificatie|verification|geverifieerd|verified)[[:space:]:]*$'
    count="(^|[^[:alnum:]/])[0-9]+[[:space:]]+((tests?|specs?|examples?|voorbeelden|scenarios?)[[:space:]]+)?${verdict}([^[:alpha:]]|$)"
    rspec='(^|[^[:alnum:]])[0-9]+ (examples?|tests?|runs?), [0-9]+ (failures?|errors?)'
    run="(npm (run )?test|yarn test|pnpm test|playwright test|rspec|rails test|pytest|go test|cargo test|swift test|mix test)[^[:alpha:]|]{0,12}${verdict}([^[:alpha:]]|$)"
    open_nl='(^|[[:space:](])(nog )?niet (bekeken|getoetst|getest|gecontroleerd)([^[:alpha:]]|$)'
    open_en='(^|[[:space:](])not (yet )?((tested|verified|checked) (in|on|against|with) |tested([.;]|$))'
    report_line=$(sed 's/\\n/\n/g' <<< "$content" \
      | command grep -iE -e "$heading" -e "$count" -e "$rspec" -e "$run" -e "$open_nl" -e "$open_en" \
      | head -1 | sed -E 's/^[[:space:]]+//' | cut -c1-120)
    if [ -n "$report_line" ]; then
      dd_emit_deny pr-discipline "PR body reports test runs or open author checks: '${report_line}'. The reviewer cannot act on that: CI shows the runs, and an open check is yours to finish before the PR. Remove it. Keep evidence of the behavior (a capture, a measurement, a reproduction) and report blockers in your handoff to the operator. This applies whatever the heading or language; a harness PR template ('## Summary', '## Test plan') is never a repository requirement."
    fi
  fi

  dd_pr_image_links "$content"

  # Currency check runs last: the content checks above are local and cheap,
  # this one costs a fetch. Only offering a PR counts, so `edit` is exempt.
  case "$pr_verb" in create|ready) ;; *) return 0 ;; esac
  grep -q -- '# allow-behind-default' <<< "$cmd" && return 0
  dd_pr_behind_base "$input" "$pr_call"
}

# allow-comment: a pull request is read against the tip of its base branch. When the head branch is behind that tip, the reviewer sees a diff that differs from what merging would produce, and the rebase lands on them instead of the author. GitHub's MERGEABLE/CLEAN answers "does it conflict", never "is it current", so it cannot stand in for this.
dd_pr_behind_base() {
  local input="$1" pr_call="$2"

  local target
  target=$(dd_pr_target_dir "$input" "$pr_call")
  if [ -n "$target" ] && [ -d "$target" ]; then
    cd "$target" 2>/dev/null || true
  fi

  git rev-parse --git-dir >/dev/null 2>&1 || return 0
  git remote get-url origin >/dev/null 2>&1 || return 0

  local head_ref="HEAD" named_head
  named_head=$(dd_pr_flag_value "$pr_call" --head)
  if [ -n "$named_head" ]; then
    git rev-parse --verify --quiet "$named_head" >/dev/null 2>&1 || return 0
    head_ref="$named_head"
  fi

  local base
  base=$(dd_pr_flag_value "$pr_call" --base)
  [ -n "$base" ] || base=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
  [ -n "$base" ] || base=$(git config --get init.defaultBranch 2>/dev/null)
  [ -n "$base" ] || return 0

  # Exact fetch: writes FETCH_HEAD only, leaving remote-tracking refs and any
  # force-with-lease baseline untouched. Offline or unknown base: stay silent
  # rather than block on a network failure.
  git fetch -q origin "refs/heads/$base" >/dev/null 2>&1 || return 0

  local behind
  behind=$(git rev-list --count "$head_ref..FETCH_HEAD" 2>/dev/null) || return 0
  [ -n "$behind" ] || return 0
  [ "$behind" -gt 0 ] 2>/dev/null || return 0

  dd_emit_deny pr-discipline "This branch is ${behind} commit(s) behind ${base}. A pull request is offered against the tip of its base, so rebase onto ${base} and resolve any conflicts before opening it; leaving that to the reviewer hands them a diff that differs from what merging would produce. GitHub reporting MERGEABLE or CLEAN answers 'does it conflict', never 'is it current'. For a deliberate exception, append '# allow-behind-default' to the command."
}

dd_pr_target_dir() {
  local input="$1" pr_call="$2" target=""
  if [[ "$pr_call" =~ ^[[:space:]]*cd[[:space:]]+(\"[^\"]+\"|\'[^\']+\'|[^[:space:]\&]+)[[:space:]]*\&\& ]]; then
    target="${BASH_REMATCH[1]}"
    target="${target#\"}"; target="${target%\"}"
    target="${target#\'}"; target="${target%\'}"
    target="${target/#\~/$HOME}"
  fi
  [ -n "$target" ] || target=$(jq -r '.cwd // .tool_input.cwd // empty' <<< "$input" 2>/dev/null)
  printf '%s' "$target"
}

dd_pr_flag_value() {
  grep -oE -- "$2[[:space:]]+(\"[^\"]*\"|'[^']*'|[^[:space:]]+)" <<< "$1" \
    | head -1 \
    | sed -E "s/^$2[[:space:]]+//; s/^[\"']//; s/[\"']\$//"
}

# allow-comment: a capture belongs in the PR body as a picture, not as a link the reviewer has to click. Two link shapes lose the picture: a markdown link or bare URL whose target is an image file, and a blob URL to a committed image without ?raw=true (GitHub renders the file page, not the bytes). The fix is spelled out in the deny so the retry lands in one attempt.
dd_pr_image_links() {
  local cmd="$1"
  grep -q -- '# allow-image-link' <<< "$cmd" && return 0

  local image_ext='\.(png|gif|jpe?g|webp|svg|mov|mp4|webm)'
  local linked
  linked=$(grep -oE "(^|[^!])\[(!([^][][^]]*)?|[^]!][^]]*)?\]\((https?://[^) ]*${image_ext}(\?[^) ]*)?)\)" <<< "$cmd" | head -1)
  if [ -n "$linked" ]; then
    dd_emit_deny pr-discipline "PR body links to an image instead of showing it: ${linked#?}. A capture is inline, so the reviewer sees it without clicking: markdown image syntax ![alt](url) with a URL that serves the bytes. For a file committed in the repo use the blob URL with ?raw=true (https://github.com/OWNER/REPO/blob/BRANCH/path.png?raw=true); otherwise publish it through the publication route of the project and embed the URL that route gives. An image may link to its own file page: [![alt](url)](page). Portrait shots go in a table with captions (two or more) or in <img width=...> (one). Append '# allow-image-link' for a deliberate link."
  fi

  local blob
  blob=$(grep -oE "(!\[[^]]*\]\(|<img[^>]*src=\"?)https?://github\.com/[^/ ]+/[^/ ]+/blob/[^) \"]*${image_ext}(\)|\"|[[:space:]])" <<< "$cmd" | head -1)
  if [ -n "$blob" ]; then
    dd_emit_deny pr-discipline "PR body embeds a committed image through its blob page URL, which renders as a link to the file page instead of the picture. Append ?raw=true to the blob URL (https://github.com/OWNER/REPO/blob/BRANCH/path.png?raw=true) so GitHub serves the image bytes inline. Append '# allow-image-link' for a deliberate exception."
  fi

  local bare
  bare=$(grep -oE "(^|[[:space:]])https?://[^ <>()]*${image_ext}(\?[^ <>()]*)?([[:space:]]|$)" <<< "$cmd" | head -1)
  if [ -n "$bare" ]; then
    dd_emit_deny pr-discipline "PR body contains a bare image URL:${bare% }. Show the picture instead of the address: ![alt](url) for a landscape shot, a captioned table for two or more portrait shots, <img src=... width=...> for a single portrait shot. Append '# allow-image-link' for a deliberate link."
  fi
  return 0
}
