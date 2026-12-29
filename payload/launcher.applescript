-- CYBERDECK login orchestrator (compiled to launcher.scpt; CyberDeck.app runs it with /usr/bin/osascript).
-- Borderless dashboard on the left (Chrome tabs behind it, if Chrome is installed), one Terminal window
-- running a tmux grid on the right.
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

	set dashW to (vw * 0.48) as integer
	set leftB to {vx, vy, vx + dashW, vy + vh}
	set rightB to {vx + dashW, vy, vx + vw, vy + vh}

	-- 4. Clear out windows from a previous boot (only ones CYBERDECK titled itself)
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
	else
		-- Terminal reads profiles at launch: make the title bar show only "CYBERDECK"
		try
			do shell script "/usr/bin/python3 " & quoted form of (root & "bin/profile_titles.py")
		end try
	end if

	-- 5. Chrome with the usual tabs (sits behind the dashboard; one click away)
	set chromeId to missing value
	if useChrome then
		try
			set chromeId to run script chromeOpen with parameters {leftB, tabURLs, dashInChrome, dashURL}
		end try
	end if

	-- 6. Dashboard: borderless native window (no tabs / address bar / title bar)
	if not dashInChrome then
		set {x1, y1, x2, y2} to leftB
		do shell script "open -n " & quoted form of (root & "DeckView.app") & " --args " & x1 & " " & y1 & " " & (x2 - x1) & " " & (y2 - y1)
	end if

	-- 7. Terminal: one window running the tmux grid (btop / matrix / netwatch / main console)
	set wasRunning to application "Terminal" is running
	tell application "Terminal"
		if not (exists settings set "Cyberpunk") then
			set nBefore to count of windows
			do shell script "open " & quoted form of (root & "Cyberpunk.terminal")
			repeat 40 times
				if (count of windows) > nBefore then exit repeat
				delay 0.25
			end repeat
			delay 0.5
			try
				close window 1 saving no
			end try
		end if
		try
			set default settings to settings set "Cyberpunk"
			set startup settings to settings set "Cyberpunk"
		end try
		activate
		if not wasRunning then delay 1
		-- size the window first so tmux starts at the final dimensions
		if (not wasRunning) and ((count of windows) > 0) then
			set t to selected tab of front window
		else
			set t to do script "printf '\\e[?25l'; clear"
			delay 0.3
		end if
		try
			set current settings of t to settings set "Cyberpunk"
		end try
		set custom title of t to "CYBERDECK"
		set title displays custom title of t to true
		set title displays shell path of t to false
		set title displays device name of t to false
		set title displays window size of t to false
		set bounds of front window to rightB
		-- DeckView watches this window: when it is fully covered the animated panes are paused
		try
			do shell script "echo " & (id of front window) & " > " & quoted form of (root & "cache/term.wid")
		end try
		delay 0.4
		do script "clear; exec " & quoted form of (root & "bin/deck_tmux.sh") in t
	end tell

	-- Re-pin Chrome (it can restore a zoomed frame while pages load) and keep it behind the dashboard
	if chromeId is not missing value then
		try
			run script chromePin with parameters {chromeId, leftB}
		end try
	end if
	if not dashInChrome then
		-- the dashboard sits at desktop level like wallpaper: it is never raised or activated
		delay 0.8
	end if
	tell application "Terminal" to activate
end run
