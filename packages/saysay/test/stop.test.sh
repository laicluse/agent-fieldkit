#!/usr/bin/env bash
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
SAYSAY="${SAYSAY_UNDER_TEST:-$ROOT/packages/saysay/bin/saysay}"
workdir="$(mktemp -d)"
trap 'rm -rf "${workdir:?}"' EXIT
export LAICLUSE_HOME="$workdir/state" XDG_DATA_HOME="$workdir/legacy"
export SAYSAY_TEST_LOG="$workdir/events"
export PATH="$workdir/bin:$PATH"
mkdir "$workdir/bin"
touch "$SAYSAY_TEST_LOG"

cat > "$workdir/bin/shortcuts" <<'SH'
#!/usr/bin/env bash
if [[ $1 == list ]]; then
  echo 'Saysay Duck'
  echo 'shortcuts checked' >> "$SAYSAY_TEST_LOG"
else
  echo "$2" >> "$SAYSAY_TEST_LOG"
fi
SH

cat > "$workdir/bin/cat" <<'SH'
#!/usr/bin/env bash
if [[ ${SAYSAY_TEST_WATCH_INPUT:-} && $# == 0 ]]; then
  echo 'waiting for input' >> "$SAYSAY_TEST_LOG"
  for ((attempt = 0; attempt < 200; attempt++)); do
    [[ -e "$LAICLUSE_HOME/input-ready" ]] && break
    sleep 0.02
  done
fi
exec /bin/cat "$@"
SH

cat > "$workdir/bin/say" <<'SH'
#!/usr/bin/env bash
text=$(cat)
echo "render $text" >> "$SAYSAY_TEST_LOG"
if [[ $text == rendering ]]; then
  echo "$$" > "$LAICLUSE_HOME/renderer-pid"
  exec sleep 15
fi
printf '%s' "$text" > "$4"
SH

cat > "$workdir/bin/afplay" <<'SH'
#!/usr/bin/env bash
if [[ $1 == -v ]]; then
  echo chime >> "$SAYSAY_TEST_LOG"
  exit
fi
text=$(cat "$1")
echo "play $text" >> "$SAYSAY_TEST_LOG"
if [[ $text == playing ]]; then
  echo "$$" > "$LAICLUSE_HOME/player-pid"
  exec sleep 15
fi
SH
chmod +x "$workdir/bin/"*
mkdir "$LAICLUSE_HOME"

await_event() {
  for ((attempt = 0; attempt < 200; attempt++)); do
    if "$@"; then return; fi
    sleep 0.02
  done
  printf 'Timed out waiting for %s\n' "$*" >&2
  cat "$SAYSAY_TEST_LOG" >&2
  exit 1
}

exited() { ! kill -0 "$1" 2>/dev/null; }
queued() { [[ $(grep -cF 'shortcuts checked' "$SAYSAY_TEST_LOG") == 2 ]]; }

"$SAYSAY" --no-context <<< playing &
playing_job=$!
await_event test -s "$LAICLUSE_HOME/player-pid"
player=$(cat "$LAICLUSE_HOME/player-pid")
"$SAYSAY" --no-context <<< queued &
queued_job=$!
await_event queued

"$SAYSAY" --stop </dev/null > "$workdir/stop-output" 2>&1 &
stop_job=$!
await_event exited "$stop_job"
wait "$stop_job"
test ! -s "$workdir/stop-output"
await_event exited "$playing_job"
await_event exited "$queued_job"
wait "$playing_job"
wait "$queued_job"
exited "$player"
! grep -Eq 'render queued|play queued|chime' "$SAYSAY_TEST_LOG" || exit 1
test "$(grep -cFx 'Saysay Duck' "$SAYSAY_TEST_LOG")" == 1
test "$(grep -cFx 'Saysay Unduck' "$SAYSAY_TEST_LOG")" == 1

"$SAYSAY" --no-context <<< rendering &
rendering_job=$!
await_event test -s "$LAICLUSE_HOME/renderer-pid"
renderer=$(cat "$LAICLUSE_HOME/renderer-pid")
"$SAYSAY" --stop
await_event exited "$rendering_job"
wait "$rendering_job"
exited "$renderer"
! grep -Fxq 'play rendering' "$SAYSAY_TEST_LOG" || exit 1

SAYSAY_TEST_WATCH_INPUT=1 "$SAYSAY" --no-context <<< preparing &
preparing_job=$!
await_event grep -Fxq 'waiting for input' "$SAYSAY_TEST_LOG"
"$SAYSAY" --stop
touch "$LAICLUSE_HOME/input-ready"
await_event exited "$preparing_job"
wait "$preparing_job"
! grep -Fxq 'render preparing' "$SAYSAY_TEST_LOG" || exit 1

"$SAYSAY" --no-context <<< 'Resumed. Naïve.'
grep -Fxq 'play Resumed. Naïve.' "$SAYSAY_TEST_LOG"
printf 'saysay stop test passed\n'
