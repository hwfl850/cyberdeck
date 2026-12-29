# Developing CyberDeck

## Layout

```
build.sh              builds dist/CyberDeck-<version>.zip
VERSION               app version; a newer bundled version re-runs setup
src/app/*.swift       CyberDeck.app: setup wizard + installer + launcher (SwiftUI, macOS 13+)
src/deckview.swift    DeckView.app: the deck window (WebKit) and its terminal panes (forkpty)
src/sync.swift        CyberDeckSync.app: Photos/Messages reader, the only thing with Full Disk Access
src/setwall.swift     sets the wallpaper on every display
src/deckd.swift       dashboard server (native, zero CPU when idle)
payload/              copied as-is to ~/.cyberdeck (scripts, web UI, wallpapers, zsh, profiles)
```

Installed layout: everything lands in `~/.cyberdeck`. There are three LaunchAgents in `~/Library/LaunchAgents`:

- `com.cyberdeck.boot` runs at login.
- `com.cyberdeck.server` serves the dashboard on 127.0.0.1:7777.
- `com.cyberdeck.sync` runs the sync helper. Keep this label as it is: the helper uses it to tell whether launchd started it.

## Dashboard server

`src/deckd.swift` is built into `Contents/Helpers/deckd`, and the installer points the `com.cyberdeck.server` LaunchAgent at `~/.cyberdeck/bin/deckd 7777`. It binds to 127.0.0.1 only and rejects any request whose `Host` header isn't `127.0.0.1` or `localhost`. Stats, network info and the radar come from native APIs (host_statistics, IOKit, SCDynamicStore, sysctl ARP, libproc). The only subprocess it starts is `ps` for the process list.

The deck window (`src/deckview.swift`) sits at desktop-icon level + 1, so normal windows always stay above it. It loads `payload/web/deck.html`, which puts the dashboard (`index.html`) in an iframe on the left and four xterm.js terminals on the right.

The panes run natively. DeckView starts each one with `forkpty` (`/bin/zsh -c …`) and streams output to the page through batched `evaluateJavaScript` calls, with backpressure. Keystrokes and resizes come back through a `deck` script-message handler, which accepts messages only from the deck page's own frame and origin. DeckView checks each half separately: when the dashboard half is covered it pauses the page, and when the terminal half is covered it SIGSTOPs btop, cmatrix and netwatch. The console is never paused. Panes that start while hidden stay stopped until they show.

`DECK_SNAPSHOT=/tmp/deck.png DeckView.app/Contents/MacOS/DeckView 0 0 1512 944` renders the deck off screen, prints each pane's first lines, saves a picture and quits. Add `?gl=0` to the URL argument to test the DOM renderer instead of WebGL.

## Testing without touching your real setup

```
# headless install into a throwaway folder: no LaunchAgents, no ~/.zshrc
build/CyberDeck.app/Contents/MacOS/CyberDeck --install-to /tmp/cdtest --no-agents --no-zshrc

# the wizard against a throwaway root (a non-default root never touches launchd or ~/.zshrc)
CYBERDECK_ROOT=/tmp/cdtest CYBERDECK_SETUP=1 build/CyberDeck.app/Contents/MacOS/CyberDeck

# jump straight to a step: welcome | tools | personal | permission | done  (or 0-4)
CYBERDECK_ROOT=/tmp/cdtest CYBERDECK_SETUP=1 CYBERDECK_STEP=tools build/CyberDeck.app/Contents/MacOS/CyberDeck
```

Other flags:

- `--setup` forces the wizard.
- `--version` prints the version.
- The headless install also accepts `--friend <name>`, `--voice on|off` and `--autoboot on|off`.

## Full Disk Access and rebuilds

macOS ties the Full Disk Access grant to the helper's code signature. Ad-hoc builds get a new signature whenever the helper's binary changes, so after that you'll need to grant access again (setup shows the Permission step).

The installer leaves an existing identical `CyberDeckSync.app` in place, so reinstalling the same build keeps the grant.
