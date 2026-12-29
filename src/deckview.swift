// CYBERDECK dashboard viewer: a borderless, chrome-less window showing the local dashboard.
// Usage: DeckView <x> <y> <w> <h> [url]   (x/y are top-left screen coordinates, like AppleScript bounds)
// Links to other sites open in the default browser. Cmd-R reloads, Cmd-Q quits.
// The window sits at desktop level: always behind normal windows, like a live wallpaper.
//
// Power: once a second (and on every app/space/screen change) it checks whether any part of the
// dashboard, or of the CYBERDECK Terminal window, is actually visible. When nothing of it can be seen
// (covered by other windows, other Space, display asleep, screen locked) the page is told to stop
// all its loops, and the btop / cmatrix / netwatch panes are frozen with SIGSTOP. They resume the
// moment any of it is visible again, so what you see never changes.
import Cocoa
import WebKit

/// Does any part of `target` show on screen? Walks the window list front-to-back and samples a grid
/// over the target: if every sample is under some normal window in front of it, it is hidden.
enum Visibility {
    static func isVisible(_ target: CGWindowID, in list: [[String: Any]]) -> Bool {
        var covers: [CGRect] = []
        for info in list {
            guard let num = info[kCGWindowNumber as String] as? Int,
                  let bd = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bd) else { continue }
            if CGWindowID(num) == target {
                if rect.width < 1 || rect.height < 1 { return false }
                let step: CGFloat = 16
                var y = rect.minY + 2
                while y < rect.maxY {
                    var x = rect.minX + 2
                    while x < rect.maxX {
                        let pt = CGPoint(x: x, y: y)
                        if !covers.contains(where: { $0.contains(pt) }) { return true }
                        x += step
                    }
                    y += step
                }
                return false
            }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            // ordinary app windows (layer 0) and screen savers / lock screen (layer >= 1000)
            if (layer == 0 || layer >= 1000), alpha > 0.05, owner != "Window Server",
               rect.width * rect.height > 2500 {
                covers.append(rect)
            }
        }
        return false // not on screen at all (other Space, minimized, closed)
    }

    static func screenOff() -> Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           (session["CGSSessionScreenIsLocked"] as? Bool) == true { return true }
        return false
    }
}

/// Which kind of Space is showing. Uses the same CoreGraphics call window managers rely on;
/// if it is ever unavailable we simply treat the Space as a desktop.
enum Spaces {
    private typealias ConnFn = @convention(c) () -> Int32
    private typealias SpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private static let fns: (ConnFn, SpacesFn)? = {
        guard let h = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let c = dlsym(h, "CGSMainConnectionID"), let s = dlsym(h, "CGSCopyManagedDisplaySpaces") else { return nil }
        return (unsafeBitCast(c, to: ConnFn.self), unsafeBitCast(s, to: SpacesFn.self))
    }()

    static func currentIsFullScreen() -> Bool {
        guard let (conn, spaces) = fns, let raw = spaces(conn()),
              let displays = raw.takeRetainedValue() as? [[String: Any]] else { return false }
        // main display's current Space: type 0 = desktop, 4 = full-screen app
        let main = displays.first
        return ((main?["Current Space"] as? [String: Any])?["type"] as? Int ?? 0) != 0
    }
}

/// Freezes / thaws the animated tmux panes (never the main console pane).
/// Each animated pane runs "cmd; :" so the program is a child of the pane's shell: tmux auto-resumes a
/// stopped pane process, but not its children, so the children are what get SIGSTOP.
final class PaneFreezer {
    private let busy = ["btop", "cmatrix", "netwatch"]
    private var stopped: Set<pid_t> = []
    /// Homebrew's tmux: /opt/homebrew on Apple Silicon, /usr/local on Intel.
    private let tmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    private func run(_ path: String, _ args: [String]) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// The running programs inside the btop / matrix / netwatch panes.
    private func programs() -> [pid_t] {
        guard let tmux else { return [] }
        let panes: Set<pid_t> = Set(run(tmux,
            ["-L", "cyberdeck", "list-panes", "-a", "-F", "#{pane_pid} #{pane_start_command}"])
            .split(separator: "\n").compactMap { line in
                let parts = line.split(separator: " ", maxSplits: 1)
                guard parts.count == 2, let pid = pid_t(parts[0]), pid > 1,
                      busy.contains(where: { parts[1].contains($0) }) else { return nil }
                return pid
            })
        guard !panes.isEmpty else { return [] }
        return run("/bin/ps", ["-axo", "pid=,ppid="]).split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ")
            guard f.count == 2, let pid = pid_t(f[0]), let ppid = pid_t(f[1]), panes.contains(ppid) else { return nil }
            return pid
        }
    }

    func freeze() {
        for pid in programs() where kill(pid, SIGSTOP) == 0 { stopped.insert(pid) }
    }

    func thaw() {
        for pid in stopped.union(programs()) { kill(pid, SIGCONT) }
        stopped.removeAll()
    }
}

final class PanelWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class DeckView: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate {
    private let url: URL
    private let rect: NSRect
    private var window: PanelWindow!
    private var web: WKWebView!
    private var dashLive = true
    private var panesLive = true
    private let freezer = PaneFreezer()
    private var ticker: Timer?
    private var sigterm: DispatchSourceSignal?
    private let widFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".cyberdeck/cache/term.wid")

    init(url: URL, topLeft rect: NSRect) {
        self.url = url
        self.rect = rect
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        let screenH = NSScreen.screens.first?.frame.height ?? rect.maxY
        let frame = NSRect(x: rect.minX, y: screenH - rect.minY - rect.height, width: rect.width, height: rect.height)
        window = PanelWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.backgroundColor = NSColor(red: 0.02, green: 0, blue: 0.05, alpha: 1)
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.title = "CYBERDECK"
        // Lives like wallpaper: just above the desktop icons, below every normal window, so clicking
        // it or relaunching it never brings it in front of other apps. Stays put in Mission Control.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]

        web = WKWebView(frame: NSRect(origin: .zero, size: frame.size), configuration: WKWebViewConfiguration())
        web.autoresizingMask = [.width, .height]
        web.navigationDelegate = self
        web.uiDelegate = self
        web.setValue(false, forKey: "drawsBackground") // no bright flash before the page paints
        window.contentView = web
        web.load(URLRequest(url: url))

        startWatching()
        showOnDesktopSpace()
    }

    // A new window lands on whatever Space is active. If that is a full-screen app's Space, hold the
    // window back until the user is on a regular desktop Space, so the dashboard lives on the desktop.
    private var waitingForDesktop: NSObjectProtocol?
    private func showOnDesktopSpace() {
        guard Spaces.currentIsFullScreen() else { present(); return }
        waitingForDesktop = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, !Spaces.currentIsFullScreen() else { return }
            if let token = self.waitingForDesktop { NSWorkspace.shared.notificationCenter.removeObserver(token) }
            self.waitingForDesktop = nil
            self.present()
        }
    }

    private func present() {
        window.orderFront(nil) // a wallpaper never takes focus from the app you're using
        soon()
        NSLog("cyberdeck: watching window %d", window.windowNumber)
    }

    // MARK: power

    private func startWatching() {
        let ticker = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.check() }
        ticker.tolerance = 0.2
        RunLoop.main.add(ticker, forMode: .common)
        self.ticker = ticker

        // react instantly (not on the next tick) to the things that usually change visibility
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(self, selector: #selector(soon), name: name, object: nil)
        }
        let dist = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked",
                     "com.apple.screensaver.didstart", "com.apple.screensaver.didstop"] {
            dist.addObserver(self, selector: #selector(soon), name: NSNotification.Name(name), object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(soon),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)

        // never leave the panes frozen behind us
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { NSApp.terminate(nil) }
        src.resume()
        sigterm = src
    }

    @objc private func soon() {
        check()
        // the window list lags a moment behind activation / space changes
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.check() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.check() }
    }

    private func check() {
        // no .excludeDesktopElements: the dashboard itself lives at desktop level and must stay in the list
        let off = Visibility.screenOff()
        let list = off ? [] : (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [[String: Any]] ?? [])

        let dash = !off && Visibility.isVisible(CGWindowID(window.windowNumber), in: list)
        if dash != dashLive {
            NSLog("cyberdeck: dashboard %@", dash ? "live" : "asleep")
            dashLive = dash
            pushLive()
        }

        guard let raw = try? String(contentsOf: widFile, encoding: .utf8),
              let wid = UInt32(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            if !panesLive { freezer.thaw(); panesLive = true }
            return
        }
        let term = !off && Visibility.isVisible(CGWindowID(wid), in: list)
        if term != panesLive {
            NSLog("cyberdeck: panes %@", term ? "live" : "frozen")
            panesLive = term
            term ? freezer.thaw() : freezer.freeze()
        }
    }

    private func pushLive() {
        web.evaluateJavaScript("window.deckSetLive && deckSetLive(\(dashLive))", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { pushLive() }

    func applicationWillTerminate(_ note: Notification) {
        freezer.thaw()
    }

    private func buildMenu() {
        let main = NSMenu()
        let item = NSMenuItem()
        main.addItem(item)
        let menu = NSMenu()
        menu.addItem(withTitle: "Reload", action: #selector(reload), keyEquivalent: "r").target = self
        menu.addItem(withTitle: "Quit CyberDeck Dashboard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = menu
        NSApp.mainMenu = main
    }

    @objc private func reload() { web.reload() }

    // Keep the dashboard in this window; send every other site to the real browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let target = action.request.url, target.host != url.host, ["http", "https"].contains(target.scheme ?? "") {
            NSWorkspace.shared.open(target)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let target = action.request.url { NSWorkspace.shared.open(target) }
        return nil
    }

    // Server may still be starting at login: retry until it answers.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation nav: WKNavigation!, withError error: Error) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.web.load(URLRequest(url: self.url))
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

let args = CommandLine.arguments.dropFirst().map { $0 }
let nums = args.prefix(4).compactMap { Double($0) }
let screen = NSScreen.screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
let rect = nums.count == 4
    ? NSRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
    : NSRect(x: 0, y: 0, width: screen.width / 2, height: screen.height)
let url = URL(string: args.count > 4 ? args[4] : "http://127.0.0.1:7777/")!

let app = NSApplication.shared
app.setActivationPolicy(.accessory) // no Dock icon: it behaves like part of the desktop
let delegate = DeckView(url: url, topLeft: rect)
app.delegate = delegate
app.run()
