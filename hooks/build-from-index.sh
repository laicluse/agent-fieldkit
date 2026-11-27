# allow-comment: sourced by hooks/pre-commit. Generated output must follow what this commit stages, never another session's unstaged edits, so versioning and builds run in a snapshot with its own copy of the index, and only after every check passes does their delta reach the commit index. A PNG renderer and fonts on PATH stay host inputs; without them a build keeps the committed image.

snapshot_begin() {
  SNAPSHOT_GIT_DIR=$(git rev-parse --absolute-git-dir) || return 1
  SNAPSHOT_TOP=$(git rev-parse --show-toplevel) || return 1
  SNAPSHOT_INDEX=${GIT_INDEX_FILE:-$SNAPSHOT_GIT_DIR/index}
  case "$SNAPSHOT_INDEX" in
    /*) ;;
    *) SNAPSHOT_INDEX="$SNAPSHOT_TOP/$SNAPSHOT_INDEX" ;;
  esac
  snapshot_work=$(mktemp -d) || return 1
  trap 'rm -rf "$snapshot_work"' 0
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  SNAPSHOT_TREE="$snapshot_work/tree"
  SNAPSHOT_ORIGINAL_INDEX="$snapshot_work/original-index"
  SNAPSHOT_WORK_INDEX="$snapshot_work/index"
  export SNAPSHOT_GIT_DIR SNAPSHOT_TOP SNAPSHOT_INDEX SNAPSHOT_TREE SNAPSHOT_ORIGINAL_INDEX SNAPSHOT_WORK_INDEX
  mkdir "$SNAPSHOT_TREE" || return 1
  cp "$SNAPSHOT_INDEX" "$SNAPSHOT_WORK_INDEX" || return 1
  GIT_INDEX_FILE="$SNAPSHOT_WORK_INDEX" git ls-files -s -z > "$SNAPSHOT_ORIGINAL_INDEX" || return 1
  GIT_INDEX_FILE="$SNAPSHOT_WORK_INDEX" git checkout-index -a -f --prefix="$SNAPSHOT_TREE/"
}

in_snapshot() {
  (cd "$SNAPSHOT_TREE" && GIT_DIR="$SNAPSHOT_GIT_DIR" GIT_WORK_TREE="$SNAPSHOT_TREE" GIT_INDEX_FILE="$SNAPSHOT_WORK_INDEX" "$@")
}

snapshot_stage_delta() {
  node "$(dirname "$0")/stage-generated-delta.mjs"
}

snapshot_end() {
  rm -rf "$snapshot_work"
  trap - 0 HUP INT TERM
}
