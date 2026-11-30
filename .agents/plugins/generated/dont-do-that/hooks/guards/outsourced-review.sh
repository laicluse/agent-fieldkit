#!/bin/bash

OUTSOURCED_REVIEW_OPENING="^[[:space:]]*([-*•]|[0-9]+[.)])?[[:space:]]*(\*\*)?"
OUTSOURCED_REVIEW_DELEGATE="(ask|have|get|let|loop in|laat|vraag|betrek)[[:space:]]+[^[:space:]]+([[:space:]]+[^[:space:]]+){0,2}[[:space:]]+((even|ff|nog|eerst|om)[[:space:]]+)?(to[[:space:]]+|a[[:space:]]+)?(review|look|reviewen|meekijken|meelezen|ernaar[[:space:]]+kijken|kijken|een[[:space:]]+review)"
OUTSOURCED_REVIEW_PROPOSAL="(zal ik|wil je dat ik|ik zou |zou ik |het lijkt me|lijkt me (goed|verstandig|slim)|ik stel voor|stel ik voor|goed om|verstandig om|handig om|laten we|i would |i'd |i suggest|i recommend|we should|you (could|might|may) want|consider|let's|it would be (good|wise|worth)|worth (asking|having))"
OUTSOURCED_REVIEW_THIRD_PARTY="(als reviewer|reviewer (vragen|toevoegen|aanvragen|erbij)|review (vragen|aanvragen) (bij|aan|van)|review (door|van) [^[:space:]]+|afstemmen met|voorleggen aan|code owners?([^[:alnum:]]|$)|as (a )?reviewer|request(ing)? (a )?review (from|of)|review from|[^[:space:]]+ (laten|even) (reviewen|meekijken|meelezen)|${OUTSOURCED_REVIEW_DELEGATE})"

outsourced_review_sentences() {
  awk '/^[[:space:]]*```/ { in_fence = !in_fence; next } !in_fence' \
    | sed -E 's/\[dont-do-that\/outsourced-review\]//g; s/`[^`]*`/X/g; s/([.!?;])[[:space:]]+/\1\n/g'
}

guard_outsourced_review() {
  local input="$1"
  local text
  text=$(dd_assistant_text "$input" 2000 "outsourced-review")
  [ -z "$text" ] && return 0
  dd_is_wip "$text" && return 0

  local sentences
  sentences=$(outsourced_review_sentences <<< "$text" | grep -viE "(niet|nooit|geen|not|never|n't)[[:space:]]")

  if grep -qiE "${OUTSOURCED_REVIEW_OPENING}${OUTSOURCED_REVIEW_DELEGATE}" <<< "$sentences" \
     || grep -iE "$OUTSOURCED_REVIEW_PROPOSAL" <<< "$sentences" | grep -qiE "$OUTSOURCED_REVIEW_THIRD_PARTY"; then
    dd_emit_block outsourced-review "Review handed to a colleague. Every change in a long-lived codebase touches someone's work; that is no reason to involve them. Settle whether the change is an improvement yourself (tests, measurement, an independent agent review via second-opinion or pride) and state the evidence. Drop the suggestion."
  fi
  return 0
}
