#!/usr/bin/env bash
# postStart: run `claude remote-control` in a detached tmux session ("claude")
# so it keeps going after the terminal closes. Attach with `tmux a -t claude`;
# stop it with `tmux kill-session -t claude`.
#
# The Claude login lives in the shared volume claude-code-shared, so one
# `claude auth login` in any dev container signs in all of them. Until then
# the session waits, and it starts Remote Control by itself once you sign in.
# If Remote Control exits (for example when the login ends, about 4 weeks
# after signing in), it waits for the next sign-in and starts again.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if ! command -v tmux >/dev/null || ! command -v claude >/dev/null; then
  echo "claude-rc: tmux or claude not installed yet, skipping"
  exit 0
fi
if tmux has-session -t claude 2>/dev/null; then
  echo "claude-rc: already running (tmux a -t claude)"
  exit 0
fi

# Override with CLAUDE_RC_PERMISSION_MODE in the host secrets file
# (acceptEdits, auto, bypassPermissions, default, dontAsk, plan).
MODE="${CLAUDE_RC_PERMISSION_MODE:-auto}"
NAME="$(basename "$ROOT")"

LOOP='
logged_in() { claude auth status 2>/dev/null | grep -q "\"loggedIn\": true"; }
while true; do
  if ! logged_in; then
    echo "claude-rc: not signed in. Run claude auth login in any dev container; this starts by itself."
    until logged_in; do sleep 30; done
  fi
  claude remote-control --name "$NAME" --permission-mode "$MODE" --spawn=same-dir
  echo "claude-rc: remote-control exited ($?); restarting in 30s (tmux kill-session -t claude to stop)"
  sleep 30
done'

tmux new-session -d -s claude -c "$ROOT" -e NAME="$NAME" -e MODE="$MODE" bash -c "$LOOP"
echo "claude-rc: started (tmux a -t claude)"
