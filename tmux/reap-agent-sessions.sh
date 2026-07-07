#!/usr/bin/env bash
#
# reap-agent-sessions — clean up agent-autoresume tmux sessions that no longer
# have a live agent, so a crashed or walked-away-from wrap doesn't linger as an
# invisible, detached session forever.
#
# The shell shim launches each agent as its own tmux session named
# `ar_claude_<pid>` / `ar_codex_<pid>`. tmux keeps a detached session alive by
# design (destroy-unattached is off by default), so when a terminal crashes or
# you close the tab, the wrap can survive headless with nothing watching it.
# This reaper is the janitor for that.
#
# SAFETY — a session is only ever reaped when it is NOT something you're using:
#   * ATTACHED sessions are never touched (you're looking at it).
#   * A session showing a usage-limit banner is never touched (it is waiting
#     for a reset the watcher will action — that's the whole point of the tool).
#   * Idle live sessions are only reaped with an explicit --orphans threshold.
# The always-on case only reaps sessions whose pane is already dead (the agent
# has exited) — pure garbage.
#
# Usage:
#   reap-agent-sessions.sh                     # dry-run: list what WOULD be reaped
#   reap-agent-sessions.sh --apply             # reap dead (agent-exited) sessions
#   reap-agent-sessions.sh --apply --orphans 60
#                                              # also reap DETACHED sessions idle
#                                              # >60 min with no limit banner
#   reap-agent-sessions.sh --socket NAME ...   # target a specific tmux socket (tests)
#   reap-agent-sessions.sh --prefix '^ar_'     # override the session-name filter
#
# Written for bash 3.2 (macOS system bash): no arrays-under-set-u, no bash-4
# parameter expansion.

TMUX_BIN="${AUTORESUME_TMUX:-tmux}"
PREFIX_RE='^ar_(claude|codex)_'
SOCK_ARGS=""          # e.g. "-L reaper_test"; unquoted on use for word-splitting
APPLY=0
ORPHAN_MINS=-1        # -1 = orphan reaping off; --orphans N (N>=0) turns it on

# Limit banners we must never reap over: a session parked on one of these is
# waiting for a reset, not abandoned. Matches Claude Code and Codex phrasings.
BANNER_RE='usage limit|session limit|limit reset|limit to reset|resets? (in|at)|try again (at|in|later)|hit your (usage|session)'

while [ $# -gt 0 ]; do
  case "$1" in
    --apply)   APPLY=1; shift ;;
    --orphans) ORPHAN_MINS="${2:-0}"; shift 2 ;;
    --socket)  SOCK_ARGS="-L ${2:?--socket needs a name}"; shift 2 ;;
    --prefix)  PREFIX_RE="${2:?--prefix needs a regex}"; shift 2 ;;
    -h|--help) sed -n '2,/^TMUX_BIN=/p' "$0" | sed 's/^#\{0,1\} \{0,1\}//;/^TMUX_BIN=/d'; exit 0 ;;
    *) echo "reap-agent-sessions: unknown arg: $1" >&2; exit 2 ;;
  esac
done

# shellcheck disable=SC2086  # SOCK_ARGS must word-split into "-L name" (or nothing)
tm() { "$TMUX_BIN" $SOCK_ARGS "$@" 2>/dev/null; }

now="$(date +%s)"
reaped=0
kept=0

# Iterate sessions in the current (or --socket) server. If there's no server,
# list-sessions prints nothing and the loop is a no-op.
while IFS="	" read -r name attached activity; do
  [ -n "$name" ] || continue
  printf '%s\n' "$name" | grep -Eq "$PREFIX_RE" || continue

  # Never disturb a session you're attached to.
  if [ "$attached" = "1" ]; then
    kept=$((kept + 1))
    continue
  fi

  # Active pane's liveness for this session.
  paneinfo="$(tm list-panes -t "$name" -F '#{pane_dead} #{pane_pid}' | head -1)"
  pdead="$(printf '%s' "$paneinfo" | awk '{print $1}')"
  ppid="$(printf '%s' "$paneinfo" | awk '{print $2}')"

  reason=""
  if [ "$pdead" = "1" ]; then
    reason="dead-pane"
  elif [ -z "$ppid" ] || ! kill -0 "$ppid" 2>/dev/null; then
    reason="pane-process-gone"
  elif [ "$ORPHAN_MINS" -ge 0 ]; then
    # Live but detached. Reap only if idle past the threshold AND not parked on
    # a usage-limit banner (which the watcher is legitimately waiting to clear).
    idle_min=$(( (now - activity) / 60 ))
    if [ "$idle_min" -ge "$ORPHAN_MINS" ]; then
      if tm capture-pane -p -t "$name" | grep -Eqi "$BANNER_RE"; then
        reason=""   # waiting for a limit reset -> keep
      else
        reason="orphan-idle-${idle_min}m"
      fi
    fi
  fi

  if [ -n "$reason" ]; then
    if [ "$APPLY" = "1" ]; then
      if tm kill-session -t "$name"; then
        echo "reaped      $name  ($reason)"
      else
        echo "kill FAILED $name  ($reason)" >&2
      fi
    else
      echo "would reap  $name  ($reason)"
    fi
    reaped=$((reaped + 1))
  else
    kept=$((kept + 1))
  fi
done <<EOF
$(tm list-sessions -F '#{session_name}	#{session_attached}	#{session_activity}')
EOF

if [ "$APPLY" = "1" ]; then
  echo "reap: ${reaped} reaped, ${kept} kept"
else
  echo "reap: ${reaped} candidate(s), ${kept} kept  (dry-run; pass --apply to act)"
fi
