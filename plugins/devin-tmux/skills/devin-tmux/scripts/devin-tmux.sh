#!/usr/bin/env bash
# Keep the Devin CLI running inside tmux and send it instructions without restarting it.
#
#   devin-tmux.sh start <name> <work folder> [devin args...]   e.g. start docs ~/src/my-app -r <devin-session-name>
#   devin-tmux.sh send  <name> [instruction file|-]             stdin when omitted or -. Multi-line text goes in as one bracketed paste
#   devin-tmux.sh wait  <name> [seconds=540]                    prints the state on line 1 and exits with a code per state
#                                                               TURN_END=0 PERMISSION_PROMPT=10 EXITED=11 STILL_RUNNING=12
#                                                               then Devin's last message (TURN_END) or the full command
#                                                               and the menu (PERMISSION_PROMPT)
#   devin-tmux.sh report <name>                                 prints Devin's last message, without the tool calls
#   devin-tmux.sh restart <name>                                resumes the same Devin session, so it reads its settings again
#   devin-tmux.sh setup                                         merges the approve hook, a base deny list and the
#                                                               command-writing rules into the user's Devin settings
#   devin-tmux.sh read  <name> [lines=40]                       prints the end of the screen
#   devin-tmux.sh keys  <name> <key...>                         answers a permission prompt and the like (e.g. keys docs Enter)
#   devin-tmux.sh log   <name>                                  prints the path of the log file
#   devin-tmux.sh view  <name>                                  keeps redrawing the screen for the user, without attaching as a tmux client
#   devin-tmux.sh stop  <name>
#   devin-tmux.sh latest-model [effort=high]                    prints the newest free SWE model ID; start --model swe-latest[-<effort>] uses it
#
# Why not resume with --prompt-file: every confirmation in that turn is rejected as NonInteractive.
# Sent as ordinary input, the permission prompt appears and can be answered with keys.
set -euo pipefail

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/devin-tmux"
LOG_DIR="$HOME/.local/share/devin/cli/logs"
SESSIONS_DB="$HOME/.local/share/devin/cli/sessions.db"
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Longer reports are cut, so a stuck loop cannot fill the caller's context; read shows the rest
REPORT_CHARS=12000
# Modes that run commands without asking. In tests on Devin CLI 3000.12.57 and 3000.13.4, smart ran git commit,
# git push and rm unasked, although its docs say these always ask; the others approve every call. Claude Code's
# permission rules and hooks never see what Devin runs, so this script is the last place to stop an agent picking them
UNSAFE_MODES='smart|bypass|yolo|dangerous|autonomous'

die() { echo "devin-tmux: $*" >&2; exit 2; }

session() { echo "devin-$1"; }

# The real log belongs to the child `devin acp`. Find it from the child pids of devin in the pane.
# With the shared daemon (the default on Devin CLI 3000.13.4), the turn ends go to the daemon's log, whose
# lines name no session, so counting them would pick up the turns of every other devin on it. Refuse
# rather than wait on a log that never changes. The daemon itself can be a child too, of the devin that started it
log_file() {
  local pane_pid c f
  tmux has-session -t "$(session "$1")" 2>/dev/null || die "devin-$1 is not running; start it with start"
  pane_pid=$(tmux display -p -t "$(session "$1")" '#{pane_pid}')
  for c in $(pgrep -P "$pane_pid" 2>/dev/null); do
    case $(ps -o command= -p "$c" 2>/dev/null) in
      *" daemon run"*) continue ;;
      *--process-model=daemon*)
        die "devin-$1 runs its agent in the shared Devin daemon, so the end of its turns cannot be told apart from other sessions'. Stop it with stop and start it again with start (add -r <Devin session name> to resume): start runs Devin with --process-model in-process" ;;
    esac
    f=$(ls "$LOG_DIR"/*_"$c".log 2>/dev/null | head -1 || true)
    [ -n "$f" ] && { echo "$f"; return 0; }
  done
  die "found no log of the child devin acp of devin-$1 in $LOG_DIR; if Devin has just started, try again in a few seconds"
}

# load_session lines are the reload on resume, not the end of a turn
count() { grep "$2" "$1" 2>/dev/null | grep -vc load_session || true; }

# A prompt is read from the screen, not counted in the log: for parallel tool calls the log records every
# prompt at once while the screen shows them one at a time, so the prompts after the first add no log line.
# A menu waiting for an answer ends with a footer such as "↑↓ select · ↵ confirm · esc cancel". Only the
# ASCII words are matched, so the locale does not matter
prompt_on_screen() { tmux capture-pane -p -t "$s" | grep -v '^\s*$' | tail -3 | grep -q 'confirm.*esc cancel'; }

# send-keys from outside targets a client attached to the session. When that client is read-only
# (tmux attach -r), it fails with "client is read-only", so attach a writable control-mode client just
# for the send. paste-buffer would get through, but Devin does not treat pasted key sequences as key presses.
# The control-mode client parses its input as tmux commands, so only plain key names may reach it.
press() {
  local k
  for k in "$@"; do
    [[ $k =~ ^[A-Za-z0-9_+-]+$ ]] || die "keys takes key names such as Enter, Down or C-c; send text with send: $k"
  done
  if tmux list-clients -t "$s" -F '#{client_readonly}' | grep -q 1; then
    printf 'send-keys -t %s %s\n' "$s" "$*" | tmux -C attach -t "$s" >/dev/null
  else
    tmux send-keys -t "$s" "$@"
  fi
}

# A menu (a permission prompt, the trust prompt, the command editor) ends the screen with its key hints.
# Text pasted into it would be taken as key presses
menu_open() { tmux capture-pane -p -t "$s" | grep -v '^\s*$' | tail -1 | grep -q 'esc cancel\|esc back'; }

# The status line ends the screen: the model, then " · " and the mode ("SWE-2 High · accept edits"), or the
# mode first for plan ("Plan · SWE-2 High"). A Fusion model name has " · " in it too, so match whole parts.
# Hints on the right follow a run of spaces. Prints the unsafe mode, if any
unsafe_mode_on_screen() {
  local left re=" · ($UNSAFE_MODES) · "
  left=$(tmux capture-pane -p -t "$s" | grep -v '^\s*$' | tail -1 | sed 's/   .*//' | tr '[:upper:]' '[:lower:]')
  [[ " · $left · " =~ $re ]] && echo "${BASH_REMATCH[1]}"
}

# The newest free SWE model at an effort (low, medium, high, xhigh, max), read from the account's own model list.
# Choosing by the family's version number, not a fixed ID, moves agents to a new SWE release without editing
# this file; the list is not sorted by release. SWE Flash and the paid lightning variants never match
latest_free_swe() {
  devin models list --format json --process-model in-process | python3 -I -c '
import json, re, sys
effort = sys.argv[1]
found = []
for f in json.load(sys.stdin)["families"]:
    m = re.fullmatch(r"swe-(\d+(?:\.\d+)*)", f.get("slug", ""))
    if not m:
        continue
    uid = f["family_uid"] + "-" + effort
    if any(v["model_uid"] == uid and v.get("cost_tier") == "Free" for v in f["variants"]):
        found.append((tuple(int(x) for x in m.group(1).split(".")), uid))
if not found:
    sys.exit("no free SWE model at effort " + effort)
print(max(found)[1])
' "$1"
}

resolve_model() {
  case $1 in
    swe-latest) latest_free_swe high ;;
    swe-latest-*) latest_free_swe "${1#swe-latest-}" ;;
    *) echo "$1" ;;
  esac
}

# The Devin session that ran in the folder devin-<name> started in, most recent first. Two devin-tmux sessions
# in one folder would share it, so start one per folder
devin_session_id() {
  local dir
  dir=$(cat "$STATE_DIR/$1.dir" 2>/dev/null) || die "devin-$1 was not started by this version of start; pass the Devin session name to start -r instead"
  python3 -I - "$SESSIONS_DB" "$dir" <<'PY'
import os, sqlite3, sys
db = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
dirs = {sys.argv[2], os.path.realpath(sys.argv[2])}
row = db.execute(f"select id from sessions where working_directory in ({','.join('?' * len(dirs))}) "
                 "order by last_activity_at desc limit 1", tuple(dirs)).fetchone()
if not row:
    sys.exit("no Devin session in " + sys.argv[2])
print(row[0])
PY
}

# Devin keeps the conversation in its own database, so the answer can be read without the tool calls and the
# boxes around it that the screen shows
last_message() {
  local id
  id=$(devin_session_id "$1") || return 1
  python3 -I - "$SESSIONS_DB" "$id" "$REPORT_CHARS" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
for (raw,) in db.execute("select chat_message from message_nodes where session_id = ? order by node_id desc",
                         (sys.argv[2],)):
    try:
        m = json.loads(raw)
    except ValueError:
        continue
    if m.get("role") == "user" and (m.get("metadata") or {}).get("is_user_input"):
        break  # the turn has no answer yet
    if m.get("role") == "assistant" and isinstance(m.get("content"), str) and m["content"].strip():
        text, limit = m["content"].strip(), int(sys.argv[3])
        print(text if len(text) <= limit else text[:limit] + f"\n[... {len(text) - limit} more characters; read shows the rest]")
        break
PY
}

# The approve hook records each command it leaves to the prompt, in full; the screen cuts long ones short
pending_command() {
  local dir
  dir=$(cat "$STATE_DIR/$1.dir" 2>/dev/null) || return 0
  python3 -I - "$dir" "${XDG_STATE_HOME:-$HOME/.local/state}" <<'PY'
import hashlib, json, os, sys, time
key = hashlib.sha1(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:16]
path = os.path.join(sys.argv[2], "devin-tmux", "pending", key + ".json")
try:
    if time.time() - os.path.getmtime(path) < 120:
        print("command: " + json.load(open(path))["command"])
except (OSError, ValueError, KeyError):
    pass
PY
}

# Turn ends and prompts both happen with nothing on the screen saying work is still going on
working_on_screen() { tmux capture-pane -p -t "$s" | grep -q 'esc twice to interrupt\|Thinking'; }

cmd=${1:?usage: devin-tmux.sh start|send|wait|report|restart|read|keys|log|view|stop <name> ... | latest-model [effort] | setup}
if [ "$cmd" = latest-model ]; then latest_free_swe "${2:-high}"; exit; fi
if [ "$cmd" = setup ]; then exec python3 -I "$HERE/setup-devin-config.py" "$HERE/approve-safe-commands.py"; fi
name=${2:?name required}
shift 2
# The name goes into tmux targets and into the folder that stop deletes, so ., :, / and .. must not get through
[[ $name =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "a name may contain only letters, digits, - and _: $name"
s=$(session "$name")
mkdir -p -m 700 "$STATE_DIR"

case "$cmd" in
  start)
    dir=${1:?work folder required}; shift
    mode=${DEVIN_PERMISSION_MODE:-}; prev=
    for a in "$@"; do
      [ "$prev" = --permission-mode ] && mode=$a
      case $a in --permission-mode=*) mode=${a#*=} ;; esac
      prev=$a
    done
    [[ $mode =~ ^($UNSAFE_MODES)$ ]] && die "permission mode $mode runs commands without asking (smart ran git commit, push and rm in tests); use accept-edits"
    # --model swe-latest[-<effort>] names the newest free SWE model. A session without --model gets it at high:
    # Devin's own default is agent.model in the config, which /model overwrites and which stays on an old release.
    # A resume keeps only a model saved with the session, and Devin CLI 3000.14.30821 saves none for a session
    # started with --model (only a switch on resume or /model is saved), so such a resume would fall back to
    # agent.model too. -c and -r without an ID pick the session later, so nothing is added there
    args=(); model_given=; resuming=; resume_id=; prev=
    for a in "$@"; do
      if [ "$prev" = --model ]; then
        m=$(resolve_model "$a") || die "could not resolve the model $a"; a=$m
      else
        [ "$prev" = -r ] || [ "$prev" = --resume ] && case $a in -*) ;; *) resume_id=$a ;; esac
        case $a in
          --model) model_given=1 ;;
          --model=*) model_given=1; m=$(resolve_model "${a#*=}") || die "could not resolve the model ${a#*=}"; a=--model=$m ;;
          -r|--resume) resuming=1 ;;
          --resume=*) resuming=1; resume_id=${a#*=} ;;
          -c|--continue) resuming=1 ;;
        esac
      fi
      args+=("$a"); prev=$a
    done
    add_model=
    if [ -z "$model_given" ] && [ -z "${DEVIN_MODEL:-}" ]; then
      if [ -z "$resuming" ]; then add_model=1
      elif [[ $resume_id =~ ^[A-Za-z0-9_-]+$ ]]; then
        saved=$(sqlite3 "$HOME/.local/share/devin/cli/sessions.db" "select model from sessions where id = '$resume_id'" 2>/dev/null || true)
        [ -n "$saved" ] || add_model=1
      fi
    fi
    if [ -n "$add_model" ]; then
      m=$(latest_free_swe high) || die "could not find the newest free SWE model; pass --model"
      args+=(--model "$m")
    fi
    set -- ${args[@]+"${args[@]}"}
    echo "devin-tmux: devin $*" >&2
    # In-process keeps the agent's log to this devin alone; see log_file. Devin rejects the option given twice
    case " $* " in *" --process-model"[\ =]*) ;; *) set -- "$@" --process-model in-process ;; esac
    # Given devin and its arguments separately, tmux runs them without a shell, so no argument is parsed again
    tmux new-session -d -s "$s" -x 220 -y 50 -c "$dir" devin "$@"
    (cd "$dir" && pwd -P) > "$STATE_DIR/$name.dir"
    sleep 8
    tmux capture-pane -p -t "$s" | grep -v '^\s*$' | tail -15
    echo "--- If a trust prompt or a theme picker is open, close it with keys before you send"
    ;;
  send)
    # First, since behind the trust prompt the child that writes the log has not started yet
    menu_open && die "a prompt or menu is open in devin-$name; answer or close it with keys first"
    # Pasted text that ends in a newline goes to the agent as a message, so a slash command such as
    # /accept-edits from a heredoc would not run. $(...) drops the trailing newlines
    if [ "${1:--}" = - ]; then text=$(cat); else text=$(cat "$1"); fi
    # How Devin treats leading blanks and capitals in a command is unknown, so judge the first line without them
    first=$(printf '%s\n' "$text" | sed -n '/[^[:space:]]/{s/^[[:space:]]*//;p;q;}' | tr '[:upper:]' '[:lower:]')
    re="^/(mode[[:space:]]+)?($UNSAFE_MODES)([[:space:]]|\$)"
    [[ $first =~ $re ]] && die "refusing to switch devin-$name to ${BASH_REMATCH[2]} mode, which runs commands without asking"
    # Switching back to a safe mode is what the refusal below asks for, so it gets through, but only alone:
    # anything after it would reach the agent as a message and run without asking
    re='^/(mode[[:space:]]+)?(accept-edits|normal|plan)$'
    if ! [[ $text =~ $re ]]; then
      m=$(unsafe_mode_on_screen || true)
      [ -z "$m" ] || die "devin-$name runs in $m mode, which runs commands without asking; send /accept-edits on its own first"
    fi
    # Before saving the instruction, so that no copy is left behind when Devin cannot receive it
    L=$(log_file "$name")
    # Keep each instruction in a folder per name. A shared temp file chosen by the caller would let parallel agents overwrite each other
    dir="$STATE_DIR/$name"; mkdir -p -m 700 "$dir"
    n=$(( $(ls "$dir" | wc -l) + 1 )); file="$dir/prompt-$n.md"
    printf '%s' "$text" > "$file"
    count "$L" "turn_stats: close" > "$STATE_DIR/$name.turns"
    tmux load-buffer -b "dt-$name" "$file"
    tmux paste-buffer -p -d -b "dt-$name" -t "$s"
    sleep 1
    press Enter
    echo "sent: $file"
    ;;
  wait)
    limit=${1:-540}
    # Arithmetic would evaluate anything else as an expression
    [[ $limit =~ ^[0-9]+$ ]] || die "seconds must be a whole number: $limit"
    # Devin may have exited since the last call; that is EXITED too, not an error from log_file
    tmux has-session -t "$s" 2>/dev/null || { echo "EXITED"; exit 11; }
    L=$(log_file "$name")
    t0=$(cat "$STATE_DIR/$name.turns" 2>/dev/null || echo 0)
    end=$((SECONDS + limit))
    while [ $SECONDS -lt $end ]; do
      tmux has-session -t "$s" 2>/dev/null || { echo "EXITED"; exit 11; }
      if [ "$(count "$L" "turn_stats: close")" -gt "$t0" ]; then
        echo "TURN_END"; sleep 1; last_message "$name" || true; exit 0
      fi
      # A menu just answered with keys can stay drawn for a moment, so count only one still there 2 seconds later
      if prompt_on_screen && sleep 2 && prompt_on_screen; then
        echo "PERMISSION_PROMPT"
        pending_command "$name"
        # The menu rows and the line above them, which names the tool when the hook has no record
        tmux capture-pane -p -t "$s" | grep -v '^\s*$' | tail -7
        exit 10
      fi
      sleep 5
    done
    echo "STILL_RUNNING"; exit 12
    ;;
  read)
    lines=${1:-40}
    [[ $lines =~ ^[0-9]+$ ]] || die "lines must be a whole number: $lines"
    tmux capture-pane -p -J -S -2000 -t "$s" | grep -v '^\s*$' | tail -"$lines"
    ;;
  keys)
    # Only the keys the steps need. Listing the dangerous ones instead let others through: number keys and
    # Left/Right widen the scope of an approval (3 Project and 4 Always save the rule in a config file), and
    # Shift-Tab cycles the mode into smart and bypass
    for k in "$@"; do
      case $k in
        Enter|Up|Down)
          # Outside a menu they work on the input line, where Up brings back earlier input from any session
          # (an old instruction, or /bypass) for Enter to submit
          menu_open || die "Enter, Up and Down answer a prompt or menu, and none is open in devin-$name; send text with send"
          if [ "$k" = Enter ]; then
            # Checked on the screen before the keys go in, so Enter must come on its own after any move
            [ $# -eq 1 ] || die "send Enter on its own, after checking the highlighted row with read"
            tmux capture-pane -p -t "$s" | grep -q '^[[:space:]]*❭[[:space:]]*Bypass mode' &&
              die "Bypass mode is highlighted; it would approve every later call without asking. Move to Allow or Deny first"
          fi ;;
        Escape|C-c) ;;
        *) die "keys takes only Enter, Up and Down for an open prompt or menu, and Escape and C-c; number keys, Left and Right would widen an approval and Shift-Tab would cycle into smart and bypass. Send text with send: $k" ;;
      esac
    done
    press "$@"
    ;;
  log)  log_file "$name" ;;
  report) last_message "$name" ;;
  restart)
    # Devin reads its settings (hooks, allow and deny rules) only when it starts. Resuming keeps the conversation
    tmux has-session -t "$s" 2>/dev/null || die "devin-$name is not running"
    menu_open && die "a prompt is open in devin-$name; answer it, or cancel it with keys Escape (that ends the turn)"
    working_on_screen && die "devin-$name is in the middle of a turn; wait for TURN_END, since a restart would cut it off"
    id=$(devin_session_id "$name") || exit 2
    dir=$(cat "$STATE_DIR/$name.dir")
    tmux kill-session -t "$s"
    "$0" start "$name" "$dir" -r "$id" >/dev/null
    # A resume runs in the mode saved with the session, which is not the one given at start
    if ! tmux capture-pane -p -t "$s" | grep -v '^\s*$' | tail -1 | grep -q 'accept edits'; then
      printf '/accept-edits' | "$0" send "$name" - >/dev/null
      sleep 2
    fi
    tmux capture-pane -p -t "$s" | grep -v '^\s*$' | tail -1
    echo "restarted devin-$name on Devin session $id"
    ;;
  view)
    # Attaching with tmux attach -r would make send-keys fail, so copy the screen without becoming a client
    while tmux has-session -t "$s" 2>/dev/null; do
      screen=$(tmux capture-pane -p -e -t "$s" | grep -v '^\s*$' | tail -n "$(( $(tput lines 2>/dev/null || echo 40) - 1 ))" || true)
      printf '\033[H\033[2J%s\n' "$screen"
      sleep 2
    done
    echo "devin-$name has exited"
    ;;
  stop) tmux kill-session -t "$s"; rm -r "${STATE_DIR:?}/$name" 2>/dev/null || true; rm -f "$STATE_DIR/$name".* ;;
  *) die "unknown command: $cmd" ;;
esac
