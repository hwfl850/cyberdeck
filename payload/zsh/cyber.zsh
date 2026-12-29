# CYBERDECK zsh layer — neon prompt, aliases, and the `deck` command.
# Loaded from ~/.zshrc. Remove the CYBERDECK block there to disable.

autoload -Uz vcs_info colors && colors
setopt PROMPT_SUBST
zstyle ':vcs_info:git:*' formats '%F{magenta}  %b%f'
zstyle ':vcs_info:*' enable git
precmd_functions+=(vcs_info)

# Exit status glyph: cyan when OK, red when the last command failed.
PROMPT=$'%F{8}╭─%f%F{cyan}[%f%F{green}%n%f%F{8}@%f%F{magenta}%m%f%F{cyan}]%f%F{8}─%f%F{cyan}[%f%F{yellow}%~%f%F{cyan}]%f${vcs_info_msg_0_}\n%F{8}╰─%f%(?.%F{cyan}.%F{red})▶%f '
RPROMPT='%F{8}⌁ %*%f'

export CLICOLOR=1
export LSCOLORS="gxfxcxdxbxegedabagacad"

alias matrix='cmatrix -b -u 4 -C cyan'
alias top='btop'
alias neofetch='fastfetch --config ~/.cyberdeck/fastfetch.jsonc'
alias netwatch='python3 ~/.cyberdeck/bin/netwatch.py'

deck() {
  local root="$HOME/.cyberdeck"
  case "$1" in
    boot)   open -a "$root/CyberDeck.app" ;;
    wall)   local wp="$(ls "$root"/wallpapers/*.png | sort -R | head -1)"
            osascript -e "tell application \"System Events\" to tell every desktop to set picture to POSIX file \"$wp\"" && echo "wallpaper -> ${wp:t}" ;;
    regen)  python3 "$root/bin/make_wallpapers.py" ;;
    sync)   launchctl kickstart -k "gui/$(id -u)/com.cyberdeck.sync" && echo "friend widget refreshing" ;;
    dash)   open "http://127.0.0.1:7777/" ;;
    setup)  open -a "$root/CyberDeck.app" --args --setup ;;
    off)    sed -i '' 's/^autoboot=.*/autoboot=off/' "$root/config"; echo "login sequence disabled" ;;
    on)     sed -i '' 's/^autoboot=.*/autoboot=on/' "$root/config"; echo "login sequence enabled" ;;
    voice)  sed -i '' "s/^voice=.*/voice=${2:-on}/" "$root/config"; echo "voice ${2:-on}" ;;
    uninstall) zsh "$root/uninstall.sh" ;;
    status) launchctl list | grep -i cyberdeck; curl -s -o /dev/null -w "dashboard http %{http_code}\n" http://127.0.0.1:7777/ ;;
    *)      print -P "%F{magenta}CYBERDECK%f commands:
  %F{cyan}deck boot%f    run the full login sequence now
  %F{cyan}deck wall%f    switch to a random neon wallpaper
  %F{cyan}deck regen%f   regenerate the wallpapers
  %F{cyan}deck dash%f    open the live dashboard in your browser
  %F{cyan}deck sync%f    refresh the photo + messages widgets
  %F{cyan}deck off/on%f  disable / enable the login sequence
  %F{cyan}deck voice off%f  mute the login greeting (or: deck voice on)
  %F{cyan}deck status%f  check background services
  %F{cyan}deck setup%f   re-run the setup walkthrough
  %F{cyan}deck uninstall%f  remove CyberDeck and restore your old setup
  %F{cyan}matrix  netwatch  top  neofetch%f" ;;
  esac
}
