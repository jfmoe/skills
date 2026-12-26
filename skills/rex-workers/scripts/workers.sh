#!/usr/bin/env bash
# Drive an architect's worker agents in Rex terminals.
#
# A worker is an interactive agent that reports its state with OSC 7501. Each one runs
# in its own tab of the architect's Rex session. The registry directory holds, per
# worker, <name>.json (its Rex block), <name>.ack (the last status the architect has
# accounted for; absent until the first message is sent), <name>.last (the last message),
# <name>.pending (the first message, until it is sent) and answers.log (every dialog answered).
#
# Rex keeps each terminal's latest status on the server with the time it arrived, so
# "state@updated_at" names one stop exactly, and a stop is new exactly when its key
# differs from the worker's ack. wait reads those records; events from
# `rex events --all` only tell it when to read again, so nothing can consume a stop
# and a killed wait loses nothing.
set -uo pipefail

usage() {
  cat <<'EOF'
usage: workers.sh <command> [args]
  start <name> <cwd> <message> -- <agent command...>
                         open a worker tab, wait until the agent is ready, send the message
  send <name> <message>  send a message and confirm the worker started a turn
  answer <name> <key...> | answer <name> --text <text>
                         answer the dialog a blocked worker shows, with keys or typed text;
                         a dialog at start is followed by the first message once the agent is ready
  wait [--once SECONDS]  wait until a worker stops, then report every stop not yet reported
  read <name> [--lines N | --pages N | --chars N]
                         print the end of a worker's screen and scrollback (default: one page,
                         the terminal's height)
  interrupt <name> [KEY] end the worker's current turn with KEY (default escape) and clear its input
  close <name> [--force] close the worker's tab and forget it (--force: even while working);
                         an adopted terminal is only forgotten
  adopt <name> <block>   register an existing Rex terminal, such as a user-chosen advisor
  ls                     list workers and their state; forgets workers whose terminal is closed
The registry is $REX_ARCHITECT_DIR, default <main worktree>/.local/architect/workers.
EOF
}

die() { echo "$*" >&2; exit 1; }

poll=${REX_ARCHITECT_POLL:-2}         # seconds between looks when the event stream is down
recheck=${REX_ARCHITECT_RECHECK:-30}  # seconds between looks without an event
grace=${REX_ARCHITECT_START_GRACE:-5} # a dialog shown this long at start needs an answer
silent=${REX_ARCHITECT_STATUS_TIMEOUT:-20} # seconds a new agent may go without any status
ready_timeout=${REX_ARCHITECT_READY_TIMEOUT:-90}
send_timeout=${REX_ARCHITECT_SEND_TIMEOUT:-20}
check_in=${REX_ARCHITECT_CHECK_IN:-7200}
report_lines=${REX_ARCHITECT_REPORT_LINES:-30} # screen lines in each stop and failure report

registry() {
  if [ -n "${REX_ARCHITECT_DIR:-}" ]; then
    echo "$REX_ARCHITECT_DIR"
    return
  fi
  local common
  # The main worktree's root, so the architect finds its workers from any worktree.
  if common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    echo "$(dirname "$common")/.local/architect/workers"
  else
    echo "$PWD/.local/architect/workers"
  fi
}
dir=$(registry)
self=$(printf '%q' "$0")
[ -n "${REX_ARCHITECT_DIR:-}" ] && self="REX_ARCHITECT_DIR=$(printf '%q' "$REX_ARCHITECT_DIR") $self"

valid_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "bad worker name: $1"; }
block_of() {
  [ -f "$dir/$1.json" ] || die "no worker named $1 in $dir"
  jq -r .block "$dir/$1.json"
}
ack_of() { cat "$dir/$1.ack" 2>/dev/null; }
set_ack() { printf '%s\n' "$2" >"$dir/$1.ack.$$" && mv "$dir/$1.ack.$$" "$dir/$1.ack"; }

# One line, tab-separated: state, key, detail.
#   state: working | idle | done | blocked | error | none (alive, no status) | exit | gone
#          | unreachable (Rex did not answer)
observe() {
  local b=$1 status rc process
  status=$(rex block call -s "$b" -b "$b" program_status 2>/dev/null)
  rc=$?
  # rex exits 3 when the target does not exist.
  if [ $rc -eq 3 ]; then printf 'gone\tgone\tthe terminal is closed\n'; return; fi
  if [ $rc -ne 0 ]; then printf 'unreachable\tunreachable\trex exited %s\n' "$rc"; return; fi
  if [ "$(jq -r '[.records[] | select(.id == null)][0].state // ""' <<<"$status")" != working ]; then
    # A working record is dropped when the program exits, so only a non-working terminal can have exited.
    if process=$(rex block call -s "$b" -b "$b" process 2>/dev/null) &&
      [ "$(jq -r '.last_exit != null' <<<"$process")" = true ]; then
      jq -r '.last_exit.exit_code as $c | "exit\texit:\($c)\texit code \($c)"' <<<"$process"
      return
    fi
  fi
  # The root record is the agent's own state, but a dialog on any record holds the
  # agent up: newer Codex builds report startup dialogs on child records such as startup/trust.
  jq -r '((.records | map(select(.state == "blocked")) | sort_by(.id != null) | first)
      // ([.records[] | select(.id == null)][0])) as $r
    | if $r == null then "none\tnone\tno OSC 7501 status"
      else [$r.state, "\($r.state)@\($r.updated_at)\(if $r.id then "#\($r.id)" else "" end)",
            ([if $r.id then "id=\($r.id)" else empty end,
              if $r.kind then "kind=\($r.kind)" else empty end,
              if $r.msg then "msg=\($r.msg)" else empty end] | join(" "))] | join("\t") end' <<<"$status"
}

# The end of a terminal's screen and scrollback, as the agent drew it: status bars
# included, soft wraps joined, runs of blank lines squeezed to one.
#   screen BLOCK [--lines N | --pages N | --chars N]   (default: $report_lines lines)
# A page is the terminal's height. --chars starts at the first whole line in the last N bytes.
screen() {
  local b=$1 unit=${2:---lines} n=${3:-$report_lines} rows
  case $unit in
    --lines) ;;
    --pages)
      rows=$(rex block call -s "$b" -b "$b" size 2>/dev/null | jq -r '.rows // 50')
      n=$((n * rows))
      ;;
    --chars) ;;
    *) die "unknown read unit $unit; use --lines, --pages or --chars" ;;
  esac
  [[ $n =~ ^[1-9][0-9]*$ ]] || die "$unit needs a positive number"
  if [ "$unit" = --chars ]; then
    local text
    text=$(rex capture -s "$b" -b "$b" --trim --unwrap 2>/dev/null | cat -s)
    if [ "$(printf '%s' "$text" | wc -c)" -le "$n" ]; then
      printf '%s\n' "$text"
    else
      printf '%s\n' "$text" | tail -c "$n" | sed 1d
    fi
  else
    rex capture -s "$b" -b "$b" --trim --unwrap 2>/dev/null | cat -s | tail -n "$n"
  fi
}

# Types the first line and pastes the rest, then presses Enter. Agents read a leading
# command such as /implement or $implement only from typed input: Claude Code wraps
# pasted text as content, so a pasted command never runs. Pasting the rest keeps its
# newlines from submitting the message early.
paste() {
  local b=$1 text=$2 first rest
  first=${text%%$'\n'*}
  rest=${text#"$first"}
  rex send -s "$b" -b "$b" "$first" >/dev/null || return 1
  if [ -n "$rest" ]; then
    rex api call -s "$b" block.event \
      "$(jq -nc --arg b "$b" --arg t "$rest" '{block_id: $b, event: {type: "paste", payload: {text: $t}}}')" >/dev/null ||
      return 1
  fi
  sleep 0.3 && rex send-key -s "$b" -b "$b" enter
}

cmd_send() {
  [ $# -eq 2 ] || die "usage: workers.sh send <name> <message>"
  local name=$1 msg=$2 b state key detail
  b=$(block_of "$name") || exit 1
  IFS=$'\t' read -r state key detail < <(observe "$b")
  if [ "$state" = working ] && [ -z "$(ack_of "$name")" ]; then
    # Before its first message a working agent is still starting, as Codex is after its
    # trust dialog: a message queued now would start a turn that wait never reports.
    local ready=$((SECONDS + ready_timeout))
    while [ "$state" = working ] && [ $SECONDS -lt $ready ]; do
      sleep 0.5
      IFS=$'\t' read -r state key detail < <(observe "$b")
    done
    [ "$state" = working ] && die "$name is still starting after ${ready_timeout}s. Read it with: $self read $name"
  fi
  case $state in
    blocked) die "$name is blocked ($detail). Answer the dialog with: $self answer $name <key...>" ;;
    none)
      # A message typed into a dialog that shows no status would answer it.
      [ -n "$(ack_of "$name")" ] ||
        die "$name has no status yet and may be showing a dialog. Read it with: $self read $name; answer a dialog with: $self answer $name <key...>"
      ;;
    exit) die "$name has ended ($detail). Read it with: $self read $name; close it with: $self close $name" ;;
    gone) die "$name has ended ($detail)." ;;
    unreachable) die "cannot reach $name: $detail" ;;
    working)
      # The agent queues the message; the stop of its current turn is reported as usual.
      paste "$b" "$msg" || die "send to $name failed"
      echo "$name was working; the message is queued behind its current turn."
      return
      ;;
  esac
  # Ack the current status before the message goes in, so wait reports only what follows.
  mkdir -p "$dir"
  set_ack "$name" "$key"
  printf '%s\n' "$msg" >"$dir/$name.last"
  rm -f "$dir/$name.pending"
  if ! paste "$b" "$msg"; then
    echo "send to $name failed, but the message may have arrived. Its screen is below; send again only if the message is not on it:"
    screen "$b"
    exit 1
  fi
  local deadline=$((SECONDS + send_timeout)) now
  while [ $SECONDS -lt $deadline ]; do
    sleep 0.5
    IFS=$'\t' read -r state now detail < <(observe "$b")
    if [ "$now" != "$key" ]; then
      echo "$name started: $state${detail:+ ($detail)}"
      return
    fi
  done
  echo "$name did not start a turn within ${send_timeout}s. Its screen is below; send again only if the message is not on it:"
  screen "$b"
  exit 1
}

# Waits until an agent that has not had a message yet is ready for one. Returns when it
# is; otherwise prints the screen and the next step, and exits 1.
await_ready() {
  local name=$1 b=$2
  # Codex reports working while it starts up, so ready means idle or done.
  local started=$SECONDS deadline=$((SECONDS + ready_timeout)) state key detail blocked_since=
  while :; do
    IFS=$'\t' read -r state key detail < <(observe "$b")
    [ "$state" = blocked ] || blocked_since=
    case $state in
      idle | done) break ;;
      blocked)
        # Some agents pass through a dialog while they start, as agy does while it signs in.
        blocked_since=${blocked_since:-$SECONDS}
        if [ $((SECONDS - blocked_since)) -ge "$grace" ]; then
          echo "$name is blocked before its first message ($detail), often a trust, sign-in or permission dialog:"
          screen "$b"
          echo "Answer it with: $self answer $name <key...>; the first message goes out once the agent is ready."
          exit 1
        fi
        ;;
      exit | gone)
        echo "$name ended before it was ready ($detail):"
        screen "$b"
        exit 1
        ;;
    esac
    # Some dialogs carry no status at all, as Codex 0.172's trust and hooks prompts do.
    if [ "$state" = none ] && [ $((SECONDS - started)) -ge "$silent" ]; then
      echo "$name has reported no OSC 7501 status for ${silent}s. Its screen:"
      screen "$b"
      echo "If the screen shows a dialog, answer it with: $self answer $name <key...>; the first message goes out once the agent is ready."
      echo "Otherwise this agent cannot be a worker; close it with: $self close $name --force"
      exit 1
    fi
    if [ $SECONDS -ge $deadline ]; then
      echo "$name is not ready after ${ready_timeout}s ($state). Its screen:"
      screen "$b"
      echo "Close it with: $self close $name --force"
      exit 1
    fi
    sleep 0.5
  done
}

cmd_start() {
  [ $# -ge 5 ] && [ "$4" = -- ] || die "usage: workers.sh start <name> <cwd> <message> -- <agent command...>"
  local name=$1 cwd=$2 msg=$3
  shift 4
  valid_name "$name"
  : "${REX_BLOCK:?run this inside a Rex terminal}"
  [ -d "$cwd" ] || die "no such directory: $cwd"
  cwd=$(cd "$cwd" && pwd)
  mkdir -p "$dir"
  if [ -f "$dir/$name.json" ]; then
    local old state _
    old=$(jq -r .block "$dir/$name.json")
    IFS=$'\t' read -r state _ < <(observe "$old")
    if [ "$state" != gone ]; then
      if [ -f "$dir/$name.pending" ] && { [ "$state" = blocked ] || [ "$state" = none ]; }; then
        die "worker $name is waiting at a startup dialog ($old, $state); answer it with: $self answer $name <key...>"
      fi
      die "worker $name already exists ($old, $state); close it first with: $self close $name$([ "$state" = working ] && echo ' --force')"
    fi
    rm -f "$dir/$name.json" "$dir/$name.ack" "$dir/$name.last" "$dir/$name.pending"
  fi

  local created b
  # --keep-open: an agent that exits leaves its screen and exit code to read.
  created=$(rex window new "$name" -s "$REX_BLOCK" -c "$cwd" --focus=false --keep-open --json -- "$@") ||
    die "rex could not open a tab for $name"
  b=$(jq -er '.block_ids[0]' <<<"$created") || die "unexpected rex output: $created"
  jq -n --arg n "$name" --arg b "$b" --arg c "$cwd" '{name: $n, block: $b, cwd: $c}' >"$dir/$name.json" ||
    die "could not register $name; its tab $b is open"

  # Kept until sent, so answering a dialog at start can send it (see answer).
  printf '%s\n' "$msg" >"$dir/$name.pending"
  await_ready "$name" "$b"
  cmd_send "$name" "$msg"
}

cmd_wait() {
  local once=
  if [ "${1:-}" = --once ]; then
    once=${2:?--once needs seconds}
  fi
  mkdir -p "$dir"
  local lock=$dir/.wait.pid
  # A second wait would report the same stops and wake the architect twice.
  if [ -f "$lock" ] && kill -0 "$(cat "$lock")" 2>/dev/null; then
    echo "A wait on $dir is already running (pid $(cat "$lock")); it will report."
    exit 0
  fi
  echo $$ >"$lock"
  trap 'exit 143' TERM INT HUP

  local tmp evpid=
  tmp=$(mktemp -d)
  trap 'rm -f "$lock"; [ -n "$evpid" ] && kill "$evpid" 2>/dev/null; rm -rf "$tmp"' EXIT
  # Subscribe before the first look, so a stop in between still arrives as an event.
  mkfifo "$tmp/events"
  rex events --all --json >"$tmp/events" 2>/dev/null &
  evpid=$!
  exec 3<"$tmp/events"

  local deadline=$((SECONDS + ${once:-$check_in})) unreachable_since= stream=1
  in_progress() {
    [ ${#working[@]} -gt 0 ] && echo "Still working: ${working[*]}"
    [ ${#waiting[@]} -gt 0 ] && echo "Dialogs reported and not answered yet: ${waiting[*]} (answer them, unless the user has them)"
    [ ${#unstarted[@]} -gt 0 ] && echo "Startup dialogs before first message: ${unstarted[*]} (answer with: $self answer <name> <key...>)"
    return 0
  }
  # An event that can end a wait: a status that is not working, removed records, an
  # exit or a closed block. They are rare enough to take from any terminal, which also
  # covers workers started after the last look and the architect's own terminal.
  relevant() {
    case $1 in
      *program_status_changed* | *program_status_removed* | *child_exited* | *block_closed*) ;;
      *) return 1 ;;
    esac
    case $1 in *'"state":"working"'*) return 1 ;; esac
    return 0
  }
  # Returns at the next relevant event, after $recheck seconds, or at the deadline.
  next_look() {
    if [ $stream -eq 0 ]; then
      sleep "$poll"
      return
    fi
    local until=$((SECONDS + recheck)) left line
    [ $deadline -lt $until ] && until=$deadline
    while :; do
      left=$((until - SECONDS))
      [ $left -le 0 ] && return
      if IFS= read -r -t "$left" line <&3; then
        relevant "$line" && return
      elif [ $? -le 128 ]; then
        # The stream ended, as when the server restarts: fall back to polling.
        stream=0
        return
      fi
    done
  }

  while :; do
    if [ -n "${REX_BLOCK:-}" ] && [ "$(observe "$REX_BLOCK" | cut -f1)" = gone ]; then
      echo "The architect's terminal is closed; nobody would read this wait."
      exit 0
    fi
    local f name b state key detail ack
    # waiting: blocked and already reported. An answer moves it on, so it keeps the wait
    # going like a working worker.
    local new=() working=() waiting=() unstarted=() settled=() unreachable=()
    for f in "$dir"/*.json; do
      [ -e "$f" ] || continue
      name=$(basename "$f" .json)
      b=$(jq -r .block "$f")
      IFS=$'\t' read -r state key detail < <(observe "$b")
      ack=$(ack_of "$name")
      if [ "$state" = unreachable ]; then
        unreachable+=("$name")
      elif [ "$state" = working ]; then
        working+=("$name")
      elif [ -z "$ack" ]; then
        if [ -f "$dir/$name.pending" ]; then
          unstarted+=("$name")
          settled+=("$name: waiting before first message ($state); answer startup dialog with: $self answer $name <key...>")
        else
          settled+=("$name: not sent a message yet ($state)")
        fi
      elif [ "$key" != "$ack" ]; then
        new+=("$name"$'\t'"$b"$'\t'"$state"$'\t'"$key"$'\t'"$detail")
      elif [ "$state" = blocked ]; then
        waiting+=("$name")
      else
        settled+=("$name: $state${detail:+ ($detail)}, reported")
      fi
    done

    if [ ${#new[@]} -gt 0 ]; then
      local line
      for line in "${new[@]}"; do
        IFS=$'\t' read -r name b state key detail <<<"$line"
        echo "== $name: $state${detail:+ ($detail)}"
        [ "$state" = gone ] || screen "$b"
        set_ack "$name" "$key"
      done
      in_progress
      exit 0
    fi

    if [ ${#unreachable[@]} -gt 0 ]; then
      unreachable_since=${unreachable_since:-$SECONDS}
      if [ $((SECONDS - unreachable_since)) -ge 30 ]; then
        echo "Rex has not answered for 30s about: ${unreachable[*]}. Check the server with: rex whoami"
        exit 1
      fi
      # Rex is not answering, so its events cannot be trusted to wake us either.
      sleep "$poll"
      continue
    fi
    unreachable_since=

    if [ ${#working[@]} -eq 0 ] && [ ${#waiting[@]} -eq 0 ]; then
      if [ ${#settled[@]} -eq 0 ]; then
        echo "No workers registered in $dir. If you have workers, this is the wrong registry: check REX_ARCHITECT_DIR."
      else
        echo "No worker is working or showing a dialog, and every stop was already reported. Check each against your dispatch record:"
        printf '  %s\n' "${settled[@]}"
      fi
      exit 0
    fi

    if [ $SECONDS -ge $deadline ]; then
      if [ -n "$once" ]; then
        echo "No new stop within ${once}s; wait again."
      else
        echo "Check-in: no new stop for $((check_in / 60)) minutes. Look at the screens of the workers still working, then wait again."
      fi
      in_progress
      exit 0
    fi
    next_look
  done
}

cmd_read() {
  [ $# -ge 1 ] || die "usage: workers.sh read <name> [--lines N | --pages N | --chars N]"
  local b
  b=$(block_of "$1") || exit 1
  rex block call -s "$b" -b "$b" program_status >/dev/null 2>&1 || die "$1's terminal is closed"
  case ${2:-} in
    '') screen "$b" --pages 1 ;;
    --lines | --pages | --chars) screen "$b" "$2" "${3:?$2 needs a number}" ;;
    *) die "usage: workers.sh read <name> [--lines N | --pages N | --chars N]" ;;
  esac
}

cmd_answer() {
  [ $# -ge 2 ] || die "usage: workers.sh answer <name> <key...> | answer <name> --text <text>"
  local name=$1 b state key now detail before
  shift
  b=$(block_of "$name") || exit 1
  IFS=$'\t' read -r state key detail < <(observe "$b")
  # A worker without status yet may be behind a dialog that hides it (see start).
  if [ "$state" != blocked ] && ! { [ "$state" = none ] && [ -z "$(ack_of "$name")" ]; }; then
    die "$name shows no dialog ($state); send messages with: $self send $name \"<message>\""
  fi
  before=$(screen "$b")
  if [ "$1" = --text ]; then
    [ $# -eq 2 ] || die "usage: workers.sh answer <name> --text <text>"
    paste "$b" "$2" || die "could not type the answer into $name"
  else
    rex send-key -s "$b" -b "$b" "$@" >/dev/null || die "could not send $* to $name"
  fi
  printf '%s\t%s\t%s\t%s\n' "$(date '+%F %T')" "$name" "${detail:-no status}" "$*" >>"$dir/answers.log"
  local deadline=$((SECONDS + 10)) answered=
  while [ $SECONDS -lt $deadline ]; do
    sleep 0.5
    IFS=$'\t' read -r state now detail < <(observe "$b")
    # A dialog that shows no status is answered when the screen changes.
    if [ "$now" != "$key" ] || { [ "$state" = none ] && [ "$(screen "$b")" != "$before" ]; }; then
      answered=1
      break
    fi
  done
  if [ -z "$answered" ]; then
    echo "$name still shows the same dialog 10s after the answer:"
    screen "$b"
    exit 1
  fi
  if [ -f "$dir/$name.pending" ] && [ -z "$(ack_of "$name")" ]; then
    # Before its first message: send it once the agent is ready, or show the next dialog.
    await_ready "$name" "$b"
    local out
    out=$(cmd_send "$name" "$(cat "$dir/$name.pending")" 2>&1) || { echo "$out"; exit 1; }
    echo "$name answered; first message sent: ${out#"$name started: "}"
    return
  fi
  # Whatever follows the answer, another dialog included, is wait's to report.
  echo "$name answered: $state${detail:+ ($detail)}"
}

# Claude Code puts a message interrupted before its first output back in its input, and
# the next message would be appended to it. Each ctrl+u clears one line or joins two, and
# does nothing on an empty input (Claude Code and Codex alike).
clear_input() {
  local lines=1 keys=() i
  [ -f "$dir/$1.last" ] && lines=$(wc -l <"$dir/$1.last")
  for ((i = 0; i < 2 * lines + 2; i++)); do keys+=(ctrl+u); done
  rex send-key -s "$2" -b "$2" "${keys[@]}" >/dev/null
}

cmd_interrupt() {
  [ $# -ge 1 ] || die "usage: workers.sh interrupt <name> [KEY]"
  local name=$1 key=${2:-escape} b state now detail
  b=$(block_of "$name") || exit 1
  IFS=$'\t' read -r state now detail < <(observe "$b")
  if [ "$state" != working ]; then
    echo "$name is not working ($state); nothing to interrupt."
    return
  fi
  rex send-key -s "$b" -b "$b" "$key" || die "could not send $key to $name"
  local deadline=$((SECONDS + 10))
  while [ $SECONDS -lt $deadline ]; do
    sleep 0.5
    IFS=$'\t' read -r state now detail < <(observe "$b")
    if [ "$state" != working ]; then
      # The architect caused this stop; wait should not report it.
      set_ack "$name" "$now"
      clear_input "$name" "$b"
      echo "$name interrupted: $state${detail:+ ($detail)}"
      return
    fi
  done
  echo "$name is still working 10s after $key:"
  screen "$b"
  exit 1
}

cmd_close() {
  [ $# -ge 1 ] || die "usage: workers.sh close <name> [--force]"
  local name=$1 force=${2:-} b state _
  b=$(block_of "$name") || exit 1
  IFS=$'\t' read -r state _ < <(observe "$b")
  if [ "$state" = working ] && [ "$force" != --force ]; then
    die "$name is working; interrupt it first, or close it with --force"
  fi
  if [ "$(jq -r '.adopted // false' "$dir/$name.json")" = true ]; then
    rm -f "$dir/$name.json" "$dir/$name.ack" "$dir/$name.last" "$dir/$name.pending"
    echo "$name forgotten; its terminal belongs to the user and stays open."
    return
  fi
  if [ "$state" != gone ]; then
    rex block close -s "$b" "$b" >/dev/null || die "rex could not close $name ($b)"
  fi
  rm -f "$dir/$name.json" "$dir/$name.ack" "$dir/$name.last" "$dir/$name.pending"
  echo "$name closed."
}

cmd_adopt() {
  [ $# -eq 2 ] || die "usage: workers.sh adopt <name> <block>"
  local name=$1 b cwd state key detail
  valid_name "$name"
  [ -f "$dir/$name.json" ] && die "worker $name already exists; close it first"
  # A full block ID names its own session; a label or short ID is looked up in the caller's.
  local scope=()
  [[ $2 == block:* ]] && scope=(-s "$2")
  b=$(rex block inspect ${scope[@]+"${scope[@]}"} "$2" --json 2>/dev/null | jq -er .block.block_id) || die "no Rex terminal $2"
  IFS=$'\t' read -r state key detail < <(observe "$b")
  [ "$state" = none ] && die "$2 reports no OSC 7501 status: it cannot be a worker."
  cwd=$(rex block call -s "$b" -b "$b" process 2>/dev/null | jq -r '.foreground.cwd // .child.cwd // ""')
  mkdir -p "$dir"
  jq -n --arg n "$name" --arg b "$b" --arg c "$cwd" '{name: $n, block: $b, cwd: $c, adopted: true}' >"$dir/$name.json"
  # Its current state is the user's business; report only what follows.
  set_ack "$name" "$key"
  echo "$name adopted: $b ($state)"
}

cmd_ls() {
  local f name b state key detail ack sent
  for f in "$dir"/*.json; do
    [ -e "$f" ] || { echo "No workers registered in $dir."; return; }
    name=$(basename "$f" .json)
    b=$(jq -r .block "$f")
    IFS=$'\t' read -r state key detail < <(observe "$b")
    if [ "$state" = gone ]; then
      printf '%s\tgone (its terminal is closed; forgotten)\t\t%s\t%s\n' "$name" "$b" "$(jq -r .cwd "$f")"
      rm -f "$dir/$name.json" "$dir/$name.ack" "$dir/$name.last" "$dir/$name.pending"
      continue
    fi
    ack=$(ack_of "$name")
    if [ -z "$ack" ]; then sent="no message sent"
    elif [ "$state" = working ]; then sent="in a turn"
    elif [ "$key" = "$ack" ]; then sent=reported
    else sent="not reported yet"
    fi
    printf '%s\t%s%s\t%s\t%s\t%s\n' "$name" "$state" "${detail:+ ($detail)}" "$sent" "$b" "$(jq -r .cwd "$f")"
  done
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
command -v jq >/dev/null || die "workers.sh needs jq"
cmd=$1
shift
case $cmd in
  start | send | answer | wait | read | interrupt | close | adopt | ls) "cmd_$cmd" "$@" ;;
  -h | --help | help) usage ;;
  *) usage >&2; exit 2 ;;
esac
