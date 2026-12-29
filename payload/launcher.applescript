-- CYBERDECK login orchestrator (compiled to launcher.scpt; CyberDeck.app runs it with /usr/bin/osascript).
-- One full-screen deck at desktop level, like a live wallpaper: dashboard on the left, live terminal panes
-- (btop / matrix / netwatch / console) on the right. Chrome (if installed) opens with your tabs, hidden
-- until you click it in the Dock.
--   osascript launcher.scpt [root]      root defaults to ~/.cyberdeck/
-- Config keys read from <root>/config: voice=on|off, dash=chrome, chrome=off, tabs=url1,url2,...
use AppleScript version "2.4"
use framework "AppKit"
use scripting additions

property dashURL : "http://127.0.0.1:7777/"
property defaultTabs : {"https://github.com", "https://claude.ai", "https://youtube.com", "https://news.ycombinator.com"}
property brewPath : "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; "

-- Chrome is driven through `run script` so this file compiles (and runs) on Macs without Chrome.
property chromeOpen : "on run {b, urls, dashFirst, dashURL}
	tell application id \"com.google.Chrome\"
		set w to make new window
		delay 0.4
		try
			set zoomed of w to false
		end try
		set bounds of w to b
		if dashFirst then
			set URL of active tab of w to dashURL
		else
			set URL of active tab of w to (item 1 of urls)
		end if
		repeat with u in (rest of urls)
			make new tab at end of tabs of w with properties {URL:(u as text)}
		end repeat
		if dashFirst then make new tab at end of tabs of w with properties {URL:(item 1 of urls)}
		set active tab index of w to 1
		return id of w
	end tell
end run"
property chromePin : "on run {wid, b}
	tell application id \"com.google.Chrome\" to set bounds of (window id wid) to b
end run"

on cfgValue(cfgPath, k)
	try
		return do shell script "sed -n 's/^" & k & "=//p' " & quoted form of cfgPath & " 2>/dev/null | tail -1"
	on error
		return ""
	end try
end cfgValue

on hasChrome()
	try
		set found to do shell script "for d in /Applications \"$HOME/Applications\"; do [ -d \"$d/Google Chrome.app\" ] && echo yes && exit; done; /usr/bin/mdfind \"kMDItemCFBundleIdentifier == 'com.google.Chrome'\" 2>/dev/null | head -1"
		return found is not ""
	on error
		return false
	end try
end hasChrome

on run argv
	set root to (POSIX path of (path to home folder)) & ".cyberdeck/"
	try
		if class of argv is list and (count of argv) > 0 then
			set root to (item 1 of argv) as text
			if root does not end with "/" then set root to root & "/"
		end if
	end try
	set cfgPath to root & "config"
	do shell script "mkdir -p " & quoted form of (root & "cache")

	-- 1. Fresh wallpaper every boot (System Events is the reliable path on macOS 14+)
	try
		set wp to do shell script "ls " & quoted form of root & "wallpapers/*.png | sort -R | head -1"
		try
			tell application "System Events" to tell every desktop to set picture to (POSIX file wp)
		on error
			do shell script quoted form of (root & "bin/setwall") & " " & quoted form of wp & " >/dev/null 2>&1 || true"
		end try
	end try

	-- 2. Make sure the telemetry server is up (its LaunchAgent normally already is)
	do shell script "curl -s -o /dev/null --max-time 1 " & dashURL & " || launchctl kickstart gui/$(id -u)/com.cyberdeck.server >/dev/null 2>&1 || true"

	if my cfgValue(cfgPath, "voice") is "on" then do shell script "(afplay /System/Library/Sounds/Submarine.aiff; say -v Samantha -r 185 'Welcome back. Cyber deck online.' 2>/dev/null || say -r 185 'Welcome back. Cyber deck online.') >/dev/null 2>&1 &"

	-- Chrome tabs: tabs=url1,url2,... in config, else the defaults. Chrome is optional (chrome=off skips it).
	set tabURLs to defaultTabs
	set rawTabs to paragraphs of (do shell script "sed -n 's/^tabs=//p' " & quoted form of cfgPath & " 2>/dev/null | tail -1 | tr ',' '\\n' | sed 's/^ *//;s/ *$//' | grep -v '^$' || true")
	if (count of rawTabs) > 0 then set tabURLs to rawTabs
	set useChrome to (my cfgValue(cfgPath, "chrome") is not "off") and my hasChrome()
	set dashInChrome to useChrome and (my cfgValue(cfgPath, "dash") is "chrome")

	-- 3. Layout from the main screen's visible frame (excludes menu bar + Dock)
	set scr to current application's NSScreen's mainScreen()
	set fullF to scr's frame()
	set visF to scr's visibleFrame()
	set screenH to (item 2 of item 2 of fullF) as integer
	set vx to (item 1 of item 1 of visF) as integer
	set vw to (item 1 of item 2 of visF) as integer
	set vh to (item 2 of item 2 of visF) as integer
	set vy to screenH - ((item 2 of item 1 of visF) as integer) - vh -- convert to top-left origin

	set fullB to {vx, vy, vx + vw, vy + vh}

	-- 4. Clear out a previous boot: the old deck, plus the tmux grid and Terminal windows that versions
	-- before 1.1 used (only windows CYBERDECK titled itself)
	do shell script brewPath & "rm -f " & quoted form of (root & "cache/term.wid") & "; tmux -L cyberdeck kill-server >/dev/null 2>&1; pkill -f 'DeckView.app/Contents/MacOS/DeckView' >/dev/null 2>&1; true"
	if application "Terminal" is running then
		tell application "Terminal"
			-- collect ids first: closing while iterating shifts the window list and skips some
			set doomed to {}
			repeat with w in (every window)
				try
					if (custom title of selected tab of w) is in {"CYBERDECK", "BTOP // SYSTEM", "NETWATCH // UPLINK", "MATRIX", "CYBERDECK // MAIN"} then set end of doomed to {id of w, tty of selected tab of w}
				end try
			end repeat
			repeat with d in doomed
				try
					do shell script "pkill -9 -t " & quoted form of (do shell script "basename " & quoted form of (item 2 of d)) & " >/dev/null 2>&1; true"
				end try
				delay 0.2
				try
					close (window id (item 1 of d)) saving no
				end try
			end repeat
		end tell
	end if

	-- 5. Chrome with the usual tabs (hidden at the end so the deck shows; one click away in the Dock)
	set chromeId to missing value
	if useChrome then
		try
			set chromeId to run script chromeOpen with parameters {fullB, tabURLs, dashInChrome, dashURL}
		end try
	end if

	-- 6. The deck: one borderless window across the whole screen. It runs its own terminal panes,
	-- sits at desktop level and is never raised or activated.
	set {x1, y1, x2, y2} to fullB
	do shell script "open -n " & quoted form of (root & "DeckView.app") & " --args " & x1 & " " & y1 & " " & (x2 - x1) & " " & (y2 - y1)

	-- 7. The Cyberpunk Terminal profile, once (checked without launching Terminal)
	set hasProfile to (do shell script "/usr/bin/defaults read com.apple.Terminal 'Window Settings' 2>/dev/null | grep -c '^    Cyberpunk = ' || true") is not "0"
	if not hasProfile then
		try
			set wasRunning to application "Terminal" is running
			do shell script "open -g " & quoted form of (root & "Cyberpunk.terminal")
			tell application "Terminal"
				repeat 40 times
					if exists settings set "Cyberpunk" then exit repeat
					delay 0.25
				end repeat
				delay 0.5
				set default settings to settings set "Cyberpunk"
				set startup settings to settings set "Cyberpunk"
				-- the import opens one window: close it (or all of Terminal, if we started it)
				if wasRunning then
					close window 1 saving no
				else
					quit
				end if
			end tell
		end try
	end if

	-- Re-pin Chrome (it can restore a zoomed frame while pages load), then hide it so the deck is what shows
	if chromeId is not missing value then
		try
			run script chromePin with parameters {chromeId, fullB}
		end try
		if not dashInChrome then
			delay 0.6
			repeat with app_ in (current application's NSRunningApplication's runningApplicationsWithBundleIdentifier:"com.google.Chrome") as list
				app_'s hide()
			end repeat
		end if
	end if
end run
