#!/usr/bin/env bash
# Wait until a worker of the architect needs attention, then report each worker that
# stopped since its last report: its name, status and the end of its screen.
# Workers are the terminals labelled herdr.architect=<architect>; start-worker.sh adds it.
# Usage: wait-workers.sh [--once SECONDS]
#   Default, for a background shell: return when a worker stops, when no worker is
#   working, or after CHECK_IN seconds (default 7200) of all still working.
#   --once SECONDS: return after at most SECONDS; for a foreground shell.
set -uo pipefail

once=
if [ "${1:-}" = --once ]; then
  once=${2:?--once needs seconds}
fi
architect=${HC_TERMINAL_ID:?run this inside an hc terminal}
label=herdr.architect=$architect

state=${XDG_STATE_HOME:-$HOME/.local/state}/herdr-architect
mkdir -p "$state"
lock=$state/$architect.pid
seen=$state/$architect.seen
touch "$seen"

# A second wait would report the same stops and wake the architect twice.
if [ -f "$lock" ] && kill -0 "$(cat "$lock")" 2>/dev/null; then
  echo "A wait for $architect is already running (pid $(cat "$lock")); it will report."
  exit 0
fi
echo $$ >"$lock"
dir=$(mktemp -d)
child=
trap '[ -n "$child" ] && kill "$child" 2>/dev/null; rm -rf "$lock" "$dir"' EXIT
trap 'exit 143' TERM INT HUP

# Each worker's current state, one line each: address, stop key or "working", name.
# A stop's key changes with every status report, so a second stop in one turn is new.
snapshot() {
  local t
  for t in $(hc ls --all --label "$label" --json | jq -r '.terminals[].address'); do
    hc get "$t" --json 2>/dev/null | jq -r '
      (.status.state // null) as $s
      | if .state == "finished" then "\(.address) \(.address):exit:\(.finished_ms) \(.name // "?")"
        elif $s == null or $s == "working" or ($s == "idle" and .turn == 0) then "\(.address) working \(.name // "?")"
        else "\(.address) \(.address):\($s):\(.status_ms) \(.name // "?")" end'
  done
}

report() {
  local t key name
  while read -r t key name; do
    echo "== $name ($t): $(hc get "$t" --json 2>/dev/null | jq -c '{state, status, turn, exit_code}')"
    hc read "$t" --lines 0 2>/dev/null | grep -Ev '^[[:space:]─━]*$' | tail -n 20
    echo "$key" >>"$seen"
  done
}

# Returns 0 when the wait is over, after printing why.
check() {
  local now stops working
  now=$(snapshot)
  stops=$(awk '$2 != "working"' <<<"$now" | grep -vwFf "$seen")
  working=$(awk '$2 == "working" {print $3}' <<<"$now" | tr '\n' ' ')
  if [ -n "$stops" ]; then
    report <<<"$stops"
    [ -n "$working" ] && echo "Still working: $working"
    return 0
  fi
  if [ -z "$now" ]; then
    echo "No workers labelled $label."
    return 0
  fi
  if [ -z "$working" ]; then
    echo "No worker is working, and every stop was already reported:"
    awk '{print "  " $3 " (" $1 ") " $2}' <<<"$now"
    return 0
  fi
  return 1
}

# Events only say when to look again; snapshot() is the truth. Subscribe first,
# so a stop between the first look and the subscription still arrives as an event.
mkfifo "$dir/events"
hc events --label "$label" --json >"$dir/events" 2>&1 &
child=$!
exec 3<"$dir/events"

deadline=$(($(date +%s) + ${once:-${CHECK_IN:-7200}}))
check && exit 0
while :; do
  left=$((deadline - $(date +%s)))
  if [ "$left" -le 0 ]; then
    echo "Check-in: still working: $(snapshot | awk '$2 == "working" {print $3}' | tr '\n' ' ')"
    exit 0
  fi
  # hc sends a heartbeat every 15 s; a minute of silence means the core is gone.
  if ! IFS= read -r -t $((left < 60 ? left : 60)) line <&3; then
    [ $(($(date +%s) + 1)) -ge "$deadline" ] && continue
    echo "hc events stopped ($(kill -0 "$child" 2>/dev/null && echo silent || echo ended)); check the core with: hc server status"
    exit 1
  fi
  if jq -e '.error' <<<"$line" >/dev/null 2>&1; then
    echo "hc events failed: $line"
    exit 1
  fi
  case $(jq -r '.method // "snapshot"' <<<"$line" 2>/dev/null) in
    heartbeat) continue ;;
    event)
      jq -e '.params | .type != "status" or (.data.status.state // "working") != "working"' <<<"$line" >/dev/null || continue
      ;;
  esac
  check && exit 0
done
