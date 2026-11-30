#!/usr/bin/env bash
# Start an interactive agent as the caller's child and give it its first task.
# Usage: start-worker.sh <name> <cwd> <task> -- <agent command...>
set -euo pipefail

if [ $# -lt 5 ] || [ "$4" != "--" ]; then
  echo "usage: start-worker.sh <name> <cwd> <task> -- <agent command...>" >&2
  exit 2
fi
name=$1 cwd=$2 task=$3
shift 4
: "${HC_TERMINAL_ID:?run this inside an hc terminal}"

screen() { hc read "$1" --lines 0 | grep -Ev '^[[:space:]─━]*$' | tail -n 20; }

# wait-workers.sh finds workers by this label, whoever their parent is.
labels=(--label "herdr.architect=$HC_TERMINAL_ID")
# Show the worker in the caller's Herdr space, one stable tab per worker name.
space=$(hc get "$HC_TERMINAL_ID" --json | jq -r '.labels["herdr.space"] // empty')
if [ -n "$space" ]; then
  tab=tb$(printf '%s/%s' "$HC_TERMINAL_ID" "$name" | shasum -a 256 | cut -c1-32)
  labels+=(--label "herdr.space=$space" --label "herdr.tab=$tab")
fi

# --no-notify: wait-workers.sh reports blocked, error and exit; hc notes would wake the caller a second time.
# --outlive-parent: if the caller's session dies, the worker and its uncommitted work stay.
hc run --bg --no-notify --outlive-parent --name "$name" --cwd "$cwd" \
  "${labels[@]}" -- "$@" >/dev/null

# The task goes in by send after the agent is ready: an argv task is not tracked,
# so the agent's startup idle would end the caller's next wait.
ready=$(hc wait "$name" --timeout 90 --json)
status=$(jq -r '.status // empty' <<<"$ready")
case $status in
  idle | done) ;;
  blocked)
    # Mark it reported so wait-workers.sh does not wake the caller with it again.
    state=${XDG_STATE_HOME:-$HOME/.local/state}/herdr-architect
    mkdir -p "$state"
    hc get "$name" --json | jq -r '"\(.address):blocked:\(.status_ms)"' >>"$state/$HC_TERMINAL_ID.seen"
    echo "$name is blocked before its task (often a trust or permission dialog). Ask the user to answer it in the Herdr window, then: hc send $name \"<task>\""
    screen "$name"
    exit 1
    ;;
  *)
    echo "$name is not ready: $(jq -c '{reason, status, exit_code}' <<<"$ready")"
    [ -z "$status" ] && echo "No OSC 7501 status after 90 s: this agent cannot be a worker."
    screen "$name"
    exit 1
    ;;
esac

if ! sent=$(hc send "$name" "$task" --json 2>&1); then
  echo "send to $name failed: $sent"
  echo "It may still have arrived: read the screen before sending again."
  screen "$name"
  exit 1
fi
echo "$name started: $(jq -c '{started, turn}' <<<"$sent")"
