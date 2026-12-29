#!/bin/zsh
# Called by launchd (com.cyberdeck.boot) at login. Waits for the desktop to settle, then runs CyberDeck.app.
root="$HOME/.cyberdeck"
grep -q '^autoboot=on' "$root/config" 2>/dev/null || exit 0
# The installer (re)loads this agent, which runs it once right away: skip that run.
skip="$root/state/skip_boot_once"
if [[ -n $(find "$skip" -mmin -5 2>/dev/null) ]]; then
  rm -f "$skip"
  exit 0
fi
rm -f "$skip"
for i in {1..30}; do pgrep -xq Dock && pgrep -xq Finder && break; sleep 1; done
sleep 4
open -a "$root/CyberDeck.app"
