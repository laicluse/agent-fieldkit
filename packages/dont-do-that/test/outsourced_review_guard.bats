#!/usr/bin/env bats

DISPATCH="$BATS_TEST_DIRNAME/../hooks/dispatch.sh"

setup() {
  export LAICLUSE_HOME="$BATS_TEST_TMPDIR/laicluse"
}

stop_with() {
  local payload
  payload=$(jq -cn --arg msg "$1" '{hook_event_name:"Stop", session_id:"outsourced-review-bats", stop_hook_active:false, last_assistant_message:$msg}')
  run bash -c 'printf "%s" "$1" | DD_AGENT=claude DD_ONLY_STOP_GUARDS=outsourced-review bash "$2"' _ "$payload" "$DISPATCH"
}

@test "proposing a colleague as reviewer blocks, even after the finish flag" {
  stop_with "🏁 De fix raakt Sams script direct. Het lijkt me goed om Sam als reviewer te vragen."
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dont-do-that/outsourced-review]"* ]]
}

@test "letting a colleague look along blocks" {
  stop_with "De PR staat klaar; laat Alex even meekijken voor de merge. 🏁"
  [[ "$output" == *"[dont-do-that/outsourced-review]"* ]]
}

@test "asking the code owner in English blocks" {
  stop_with "Done. I would ask the code owner to review this before merging. 🏁"
  [[ "$output" == *"[dont-do-that/outsourced-review]"* ]]
}

@test "reporting evidence without a review handoff passes" {
  stop_with "Geverifieerd: de dry run over de deployrange vindt beide PR's en de suite is groen. 🏁"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a backticked name in a review proposal still blocks" {
  stop_with "I would ask \`Sam\` to review this before merging. 🏁"
  [[ "$output" == *"[dont-do-that/outsourced-review]"* ]]
}

@test "reporting review status without proposing one passes" {
  stop_with "I did not request a review; all tests passed. I requested a review from the code owner as requested. 🏁"
  [ -z "$output" ]
}

@test "a reviewer phrase inside backticks or a code fence passes" {
  stop_with $'De skill heet `review-bot-party` en zoekt naar `as a reviewer`.\n```\ngh pr edit --add-reviewer x # as reviewer\n```\n🏁'
  [ -z "$output" ]
}

@test "proposing own verification that mentions review passes" {
  stop_with "We should run the full suite to review the regression coverage. 🏁"
  [ -z "$output" ]
}

@test "an imperative handoff, also as a list item, blocks" {
  stop_with "Ask Sam to review this before merging. 🏁"
  [[ "$output" == *"[dont-do-that/outsourced-review]"* ]]
  stop_with $'Klaar:\n- Laat Sam meekijken voor de merge.\n🏁'
  [[ "$output" == *"[dont-do-that/outsourced-review]"* ]]
}

@test "the Codex Stop dispatch blocks the same proposal" {
  payload=$(jq -cn --arg msg "We should have Sam take a look before merging." '{hook_event_name:"Stop", session_id:"outsourced-review-bats", stop_hook_active:false, last_assistant_message:$msg}')
  run bash -c 'printf "%s" "$1" | DD_AGENT=codex DD_ONLY_STOP_GUARDS=outsourced-review bash "$2"' _ "$payload" "$DISPATCH"
  [[ "$output" == *"outsourced-review"* ]]
}

@test "negations and the CODEOWNERS file pass" {
  stop_with "We should update the CODEOWNERS file. I wouldn't ask Sam to review this. 🏁"
  [ -z "$output" ]
}

@test "a longer recipient blocks, an indented code fence passes" {
  stop_with "Ask the code owner to review this. 🏁"
  [[ "$output" == *"[dont-do-that/outsourced-review]"* ]]
  stop_with $'Voorbeeld:\n   ```\n   We should ask Sam to review it.\n   ```\n🏁'
  [ -z "$output" ]
}
