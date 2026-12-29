#!/bin/zsh
# Removes CYBERDECK: login items, background services, helper apps, private cache and the shell hook,
# then restores the wallpaper and Terminal profile you had before installing.
root="$HOME/.cyberdeck"
uid=$(id -u)
echo "Removing CYBERDECK..."

# 1. background services (login sequence, dashboard server, photo/messages sync)
for a in com.cyberdeck.boot com.cyberdeck.server com.cyberdeck.sync; do
  launchctl bootout "gui/$uid/$a" 2>/dev/null
  rm -f "$HOME/Library/LaunchAgents/$a.plist"
done

# 2. running pieces + helper apps (the deck itself last, if this runs in its console: see the end)
[[ -z $CYBERDECK_PANE ]] && pkill -f 'DeckView.app/Contents/MacOS/DeckView' 2>/dev/null
pkill -f 'CyberDeckSync.app/Contents/MacOS/CyberDeckSync' 2>/dev/null
rm -rf "$root/DeckView.app" "$root/CyberDeckSync.app" "$root/CyberDeck.app"

# 3. private cache (photo copies + message previews) and the shell hook
rm -rf "$root/cache"
[[ -f "$HOME/.zshrc" ]] && perl -0pi -e 's/\n?# >>> CYBERDECK >>>.*?# <<< CYBERDECK <<<\n//s' "$HOME/.zshrc"

# 4. restore the desktop picture(s) saved at install time (one line per display)
prev="$root/state/prev_wallpaper"
if [[ -s $prev ]]; then
  i=0
  while IFS= read -r pic; do
    (( i++ ))
    [[ -f $pic ]] || continue
    osascript -e "tell application \"System Events\" to set picture of desktop $i to POSIX file \"$pic\"" >/dev/null 2>&1 ||
      osascript -e "tell application \"System Events\" to tell every desktop to set picture to POSIX file \"$pic\"" >/dev/null 2>&1
  done < "$prev"
fi
rm -f "$root/state/installed"

# 5. Terminal back to its stock profile
defaults write com.apple.Terminal "Default Window Settings" -string Basic
defaults write com.apple.Terminal "Startup Window Settings" -string Basic

# 6. Full Disk Access entry (macOS usually only lets you remove it by hand)
tccutil reset SystemPolicyAllFiles com.cyberdeck.sync >/dev/null 2>&1
echo
echo "Done. One manual step: open System Settings > Privacy & Security > Full Disk Access"
echo "and remove \"CyberDeck Sync\" from the list (select it, then click -), if it is still there."
echo
echo "Your settings and scripts remain in ~/.cyberdeck (delete them with: rm -rf ~/.cyberdeck)."
echo "Homebrew tools (btop, cmatrix, fastfetch, figlet, lolcat) and the font were left installed."

# The tmux grid that versions before 1.1 used, if one is still around.
[[ -z $TMUX ]] && for p in /usr/local/bin /opt/homebrew/bin; do [[ -x $p/tmux ]] && "$p/tmux" -L cyberdeck kill-server 2>/dev/null; done
# Last: the deck. When this runs in its console (deck uninstall), closing the deck ends this script too.
if [[ -n $CYBERDECK_PANE ]]; then
  echo "Closing the deck..."
  sleep 2
  pkill -f 'DeckView.app/Contents/MacOS/DeckView' 2>/dev/null
fi
