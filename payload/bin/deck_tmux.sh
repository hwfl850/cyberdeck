#!/bin/zsh
# Builds the CYBERDECK tmux grid inside the current terminal:
#   ┌───────────────┬────────┐
#   │ btop          │ matrix │
#   │               ├────────┤
#   │               │ netwat │
#   ├───────────────┴────────┤
#   │ main console (focused) │
#   └────────────────────────┘
# Homebrew lives in /opt/homebrew on Apple Silicon and /usr/local on Intel.
for p in /usr/local/bin /opt/homebrew/bin; do [[ -d $p ]] && PATH="$p:$PATH"; done; export PATH
root="$HOME/.cyberdeck"
T=(tmux -L cyberdeck -f "$root/tmux.conf")
"${T[@]}" kill-server 2>/dev/null
cols=$(tput cols); rows=$(tput lines)
top=$(( rows * 48 / 100 )); (( top < 25 )) && top=25          # btop needs >= 80x24
side=$(( cols - 81 )); (( side > 46 )) && side=46
# The animated panes run as "cmd; :" (not "exec cmd") so each program is a child of a tiny shell.
# DeckView pauses them with SIGSTOP while the window is covered; tmux would instantly SIGCONT a
# pane's own process, but leaves a grandchild alone.

btop_p=$("${T[@]}" new-session -d -s deck -x "$cols" -y "$rows" -P -F '#{pane_id}' "btop; :")
main_p=$("${T[@]}" split-window -v -t "$btop_p" -l $(( rows - top - 1 )) -P -F '#{pane_id}' "exec '$root/bin/boot_console.sh'")
if (( side >= 28 )); then   # wide enough: matrix + netwatch beside btop
  mat_p=$("${T[@]}" split-window -h -t "$btop_p" -l "$side" -P -F '#{pane_id}' "cmatrix -b -u 5 -C magenta; :")
else                        # narrow: put them beside the main console instead
  mat_p=$("${T[@]}" split-window -h -t "$main_p" -l 34 -P -F '#{pane_id}' "cmatrix -b -u 5 -C magenta; :")
fi
"${T[@]}" split-window -v -t "$mat_p" -l 60% "python3 '$root/bin/netwatch.py'; :"
"${T[@]}" select-pane -t "$main_p"
exec "${T[@]}" attach -t deck
