#!/usr/bin/env bash
#
# Unit test for reap-agent-sessions.sh. Runs entirely on a private tmux socket
# (tmux -L ...) so it can NEVER see or touch your real sessions. Verifies:
#   - a dead-pane session (agent exited) is reaped
#   - a live detached session is KEPT without --orphans
#   - a live idle detached session IS reaped with --orphans
#   - a session showing a usage-limit banner is KEPT even with --orphans
#
# Skips cleanly if tmux isn't installed. Run:  bash tests/test_reap_agent_sessions.sh
#
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
REAP="$ROOT/tmux/reap-agent-sessions.sh"

if ! command -v tmux >/dev/null 2>&1; then
  echo "SKIP: tmux not installed"
  exit 0
fi

SOCK="ar_reaptest_$$"
TM="tmux -L $SOCK"

# shellcheck disable=SC2317  # invoked indirectly via the EXIT trap
cleanup() { $TM kill-server 2>/dev/null || true; }
trap cleanup EXIT

reap() { bash "$REAP" --socket "$SOCK" "$@"; }
alive() { $TM has-session -t "$1" 2>/dev/null; }

fail() { echo "FAIL: $1"; $TM list-sessions 2>/dev/null || true; exit 1; }

$TM kill-server 2>/dev/null || true

# Bootstrap the server with a real (live) session first, THEN turn on
# remain-on-exit so the dead-pane session persists for us to detect (a dead
# pane mirrors a crashed/exited agent).
$TM new-session -d -s ar_claude_live 'sleep 300'     # live, detached, no banner
$TM set-option -g remain-on-exit on
$TM new-session -d -s ar_claude_dead 'true'          # exits -> dead pane persists
$TM new-session -d -s ar_claude_wait \
  "printf 'You'\''ve hit your usage limit. Try again at 3:45pm.\n'; sleep 300"
sleep 1  # let 'true' exit and the banner render

# 1) dry-run must flag the dead pane and nothing else.
out="$(reap)"
echo "$out" | grep -q 'would reap  ar_claude_dead' || fail "dry-run did not flag dead pane ($out)"
echo "$out" | grep -q 'ar_claude_live'             && fail "dry-run wrongly flagged a live session"
echo "$out" | grep -q 'ar_claude_wait'             && fail "dry-run wrongly flagged the banner session"

# 2) --apply (no --orphans) reaps ONLY the dead pane.
reap --apply >/dev/null
alive ar_claude_dead && fail "dead pane not reaped by --apply"
alive ar_claude_live || fail "live session wrongly reaped by --apply"
alive ar_claude_wait || fail "banner session wrongly reaped by --apply"

# 3) --apply --orphans 0 reaps the idle live session but KEEPS the banner one.
reap --apply --orphans 0 >/dev/null
alive ar_claude_live && fail "idle orphan not reaped with --orphans"
alive ar_claude_wait || fail "banner session reaped with --orphans (must be kept)"

echo "PASS: reaper reaps dead + idle-orphan sessions, protects live + limit-banner sessions"
