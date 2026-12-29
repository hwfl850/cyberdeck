#!/bin/zsh
# CYBERDECK main console: animated boot sequence -> banner -> fastfetch -> interactive shell.
# Homebrew lives in /opt/homebrew on Apple Silicon and /usr/local on Intel.
for p in /usr/local/bin /opt/homebrew/bin; do [[ -d $p ]] && PATH="$p:$PATH"; done; export PATH
# Basic ANSI slots: the Cyberpunk Terminal profile maps these to exact neon shades.
C=$'\e[96m'; P=$'\e[95m'; G=$'\e[92m'; Y=$'\e[93m'; D=$'\e[90m'; W=$'\e[1;97m'; R=$'\e[0m'
cols=$(tput cols)

type_out() { # typewriter effect
  local s="$1" i
  for (( i = 0; i < ${#s}; i++ )); do printf '%s' "${s:$i:1}"; sleep 0.008; done
  printf '\n'
}

step() { # label with animated dots + status
  local label="$1" n=$(( 44 - ${#1} )) i
  printf "  ${D}[${C}%s${D}]${R} %s " "$(date +%H:%M:%S)" "$label"
  for (( i = 0; i < n; i++ )); do printf "${D}.${R}"; sleep 0.006; done
  printf " ${G}[ OK ]${R}\n"
}

progress() {
  local label="$1" width=$(( cols > 70 ? 34 : 20 )) i
  for (( i = 0; i <= width; i++ )); do
    printf "\r  ${P}%-14s${R} ${C}" "$label"
    printf '█%.0s' $(seq 1 $i); printf "${D}"; printf '░%.0s' $(seq 1 $(( width - i )) 2>/dev/null)
    printf "${R} ${W}%3d%%${R}" $(( i * 100 / width ))
    sleep 0.012
  done
  printf '\n'
}

clear
printf '\e[?25l' # hide cursor during boot
type_out "${G}CYBERDECK BIOS v9.4.1 — (c) 2077 NIGHT CITY SYSTEMS${R}"
type_out "${D}memtest: $(( $(sysctl -n hw.memsize) / 1073741824 ))G OK   cpu: $(sysctl -n machdep.cpu.brand_string)${R}"
echo
step "Initializing neural interface"
step "Mounting encrypted volumes"
step "Spinning up ICE countermeasures"
step "Bypassing corporate firewall"
step "Handshake with orbital relay"
echo
progress "DECRYPTING"
progress "SYNCING"
echo
sleep 0.2
clear
# The banner only shows when there is room; the greeting + fastfetch + prompt always fit.
(( $(tput lines) >= 30 )) && { figlet -f slant -w "$cols" "CYBERDECK" 2>/dev/null | lolcat -S 40 -p 1.2 2>/dev/null || echo "${P}CYBERDECK${R}"; }
hour=$(date +%H)
if   (( hour < 5 ));  then part="NIGHT SHIFT"
elif (( hour < 12 )); then part="GOOD MORNING"
elif (( hour < 18 )); then part="GOOD AFTERNOON"
else part="GOOD EVENING"; fi
name=$(id -F 2>/dev/null | awk '{print toupper($1)}')
type_out "  ${P}>>${R} ${W}${part}, ${name:-OPERATOR}.${R} ${G}ACCESS GRANTED.${R}"
echo
printf "\e[?7l"   # clip long fastfetch lines instead of wrapping them
fastfetch --config "$HOME/.cyberdeck/fastfetch.jsonc" 2>/dev/null
printf "\e[?7h"
printf '\e[?25h'
echo "  ${D}type ${C}deck help${D} for cyberdeck commands${R}"
exec zsh -l
