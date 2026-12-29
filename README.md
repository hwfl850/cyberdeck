# CYBERDECK

Log in to your Mac and get a neon terminal console, a live dashboard and a cyberpunk wallpaper, laid out for you in about ten seconds.

![The CyberDeck setup window](docs/setup.png)

## What you get

- **A login sequence.** When you log in, CyberDeck sets a neon wallpaper and opens the deck: one borderless window across the screen with the dashboard on the left and four live terminal panes on the right (btop, cmatrix, a network monitor and a console you can type in), joined by one neon frame.
- **It stays in the background.** The deck sits at desktop level like a live wallpaper, so it's always behind your other windows and never pops in front. You can still click the console and type in it while other windows sit on top.
- **The dashboard.** Clock, system stats, network, quick links and, if you want it, a "memory bank" of photos of one person plus their unread iMessages. It's served from `127.0.0.1:7777` and never leaves your Mac.
- **No Terminal juggling.** The deck runs its panes itself on pseudo-terminals and draws them with [xterm.js](https://xtermjs.org). There's no tmux and no Terminal window to manage. In the deck, **⌘R** reloads it (the panes keep running) and **⌘Q** quits it.
- **A shell theme.** A two-line neon zsh prompt, a Cyberpunk Terminal profile and the `deck` command.
- **Optional extras.** A spoken greeting, and Chrome opened with your tabs, hidden until you click it in the Dock (Chrome isn't required).

## Install

1. Download `CyberDeck-<version>.zip` from [Releases](../../releases), unzip it and open **CyberDeck.app**.
2. The app isn't notarized. If macOS blocks it, open **System Settings › Privacy & Security**, scroll down and click **Open Anyway**.
3. On macOS 14 and earlier you can instead right-click the app and choose **Open**.

You can run it from Downloads. Setup copies everything to `~/.cyberdeck`, including the app itself.

## Setup (about a minute)

The setup window walks you through five steps:

1. **Welcome.** What's about to happen.
2. **Tools.** Checks Homebrew, btop, cmatrix, fastfetch, figlet, lolcat and the JetBrainsMono Nerd Font. The list updates live. **Install missing** opens Terminal with the exact `brew` commands. You can continue without them, but the deck will be missing those panes.
3. **Personalise.** An optional first name for the memory-bank/comms widget, a voice greeting toggle and a start-at-login toggle. Clicking **Install** installs, and running it again is safe.
4. **Permission.** Shown only if you entered a name. Reading Photos and Messages needs Full Disk Access, and macOS doesn't offer a yes/no prompt for it. **Grant access** opens a small CyberDeck Sync window and the right Settings pane: drag the icon into the list (or switch it on). The window closes itself once access works.
5. **Done.** Press **Launch CyberDeck** to see it.

After setup, opening CyberDeck.app runs the boot sequence. To get the setup window back, hold **Option** while opening it, or run `deck setup`. Updating is the same as installing: open a newer CyberDeck.app and setup runs again, keeping your settings.

## Commands

| Command | What it does |
| --- | --- |
| `deck boot` | Run the login sequence now |
| `deck wall` | Switch to a random CyberDeck wallpaper |
| `deck regen` | Regenerate the wallpapers |
| `deck dash` | Open the dashboard in your browser |
| `deck sync` | Refresh the photos/messages widget now |
| `deck on` / `deck off` | Turn the login sequence on or off |
| `deck voice on\|off` | Turn the spoken greeting on or off |
| `deck status` | Show the background services and the dashboard's status |
| `deck setup` | Reopen the setup window |
| `deck uninstall` | Remove CyberDeck |

Plus `matrix`, `netwatch`, `neofetch` (→ fastfetch) and `top` (→ btop).

Settings live in `~/.cyberdeck/config`, one `key=value` per line:

```
voice=on                 spoken greeting
autoboot=on              run at login
friend=Alex              first name for the memory-bank/comms widget (blank = off)
chrome=off               never open Chrome
dash=chrome              also open the dashboard as Chrome's first tab, and leave Chrome showing
tabs=https://github.com,https://news.ycombinator.com   Chrome tabs to open
```

## Privacy

- Everything runs locally. The dashboard server listens only on `127.0.0.1` and rejects requests whose `Host` header isn't localhost, so other websites can't read it through DNS rebinding. Nothing is uploaded anywhere.
- Full Disk Access goes to **CyberDeck Sync** only: a small helper whose only job is to read Messages and Photos for the one person you named. Terminal, Python and your shell never get it.
- The helper caches up to 80 resized photos and the unread messages in `~/.cyberdeck/cache` (mode 600). `deck uninstall` deletes the cache.
- If you leave the name blank, the helper never asks for access and the widget shows "standby".

## Battery notes

- The deck checks each half separately. The dashboard pauses all of its timers and animations when its half is covered, the screen sleeps or the Mac locks.
- CyberDeck Sync checks Messages with one cheap `stat` every 15 s and re-reads only when something changed. It rescans Photos every 5 minutes (one quick query; only new photos are copied), keeping up to 500 photos of the person.
- The login sequence runs once per login, and only while `autoboot=on`. `deck off` disables it.
- btop, cmatrix and the network monitor are frozen (SIGSTOP) whenever the terminal half is fully covered, and resume when you can see it again. Hidden panes aren't drawn either. The console is never frozen.
- The dashboard server is a small native binary (`deckd`). It reads system stats directly and uses no CPU between requests.

## Uninstall

```
deck uninstall
```

This removes the LaunchAgents, the helper apps, the cache and the `~/.zshrc` block, restores the wallpaper you had before installing and sets Terminal back to its Basic profile. Then remove **CyberDeck Sync** from System Settings › Privacy & Security › Full Disk Access, and delete `~/.cyberdeck` if you don't want to keep your config.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`). Xcode itself isn't required.

```
./build.sh
```

This builds universal (Apple Silicon + Intel) binaries, ad-hoc signs everything and writes `dist/CyberDeck-<version>.zip`. See [docs/DEVELOPING.md](docs/DEVELOPING.md) for the layout and how to test without touching your real setup.

## License

MIT. See [LICENSE](LICENSE).

The deck bundles [xterm.js](https://github.com/xtermjs/xterm.js) with its fit and WebGL add-ons (MIT, © The xterm.js authors). Their license is in `payload/web/vendor/LICENSE.xterm.txt`.
