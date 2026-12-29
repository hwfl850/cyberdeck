// CYBERDECK deck: one borderless window that sits at desktop level like a live wallpaper.
// Left: the dashboard (http://127.0.0.1:7777/). Right: four terminal panes (btop, matrix, netwatch and
// a console) that this app runs itself on pseudo-terminals and draws with xterm.js. No tmux, no Terminal.
// Usage: DeckView <x> <y> <w> <h> [url]   (x/y are top-left screen coordinates, like AppleScript bounds)
// Links to other sites open in the default browser. Cmd-R reloads (the panes keep running), Cmd-Q quits.
//
// Power: once a second (and on every app/space/screen change) it checks which half of the window can
// actually be seen. A hidden dashboard stops all its loops; a hidden terminal half freezes btop, matrix
// and netwatch with SIGSTOP (never the console). They resume the moment any of it shows again.
import Cocoa
import WebKit

/// Fraction of the window the dashboard takes; deck.html uses the same 48%.
let dashFraction: CGFloat = 0.48

/// Does any part of `target` show on screen? Walks the window list front-to-back and samples a grid
/// over the region `part(windowBounds)`: if every sample is under a normal window in front, it's hidden.
enum Visibility {
    static func isVisible(_ target: CGWindowID, in list: [[String: Any]], part: (CGRect) -> CGRect = { $0 }) -> Bool {
        var covers: [CGRect] = []
        for info in list {
            guard let num = info[kCGWindowNumber as String] as? Int,
                  let bd = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: bd) else { continue }
            if CGWindowID(num) == target {
                let rect = part(bounds)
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
               bounds.width * bounds.height > 2500 {
                covers.append(bounds)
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

/// One program running on its own pseudo-terminal. Everything happens on the main queue.
final class Pane {
    let id: String
    let animated: Bool          // frozen while the terminal half is hidden
    private let first: String   // zsh script for the first run
    private let again: String   // and for every restart
    private(set) var pid: pid_t = 0
    private var master: Int32 = -1
    private var reader: DispatchSourceRead?
    private var exitWatch: DispatchSourceProcess?
    private var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
    private var runs = 0
    private var started = Date()
    private var history: [UInt8] = []  // console only: replayed when the page reloads
    var pending: [UInt8] = []          // output not yet handed to the page
    private var paused = false
    private var frozen = false   // animated panes: SIGSTOPped while their half is hidden
    var onOutput: (() -> Void)?

    init(id: String, animated: Bool, first: String, again: String? = nil) {
        self.id = id
        self.animated = animated
        self.first = first
        self.again = again ?? first
    }

    var running: Bool { pid > 0 }

    /// The page attached (or re-attached after a reload) with this many cells.
    func attach(cols: Int, rows: Int) {
        resize(cols: cols, rows: rows)
        if running {
            if !animated { pending = history }  // console: put its screen back
            kill(-pid, SIGWINCH)                // the others simply redraw
            onOutput?()
        } else if runs == 0 {
            spawn()
        }
    }

    func resize(cols: Int, rows: Int) {
        size.ws_col = UInt16(max(2, min(cols, 1000)))
        size.ws_row = UInt16(max(2, min(rows, 1000)))
        if master >= 0 { _ = ioctl(master, TIOCSWINSZ, &size) } // the kernel sends SIGWINCH
    }

    func input(_ text: String) {
        guard master >= 0 else { return }
        let bytes = Array(text.utf8)
        var off = 0
        while off < bytes.count {
            let n = bytes[off...].withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
            if n > 0 { off += n } else if n < 0 && errno == EINTR { continue } else { break } // full: drop
        }
    }

    func signalGroup(_ sig: Int32) { if pid > 0 { kill(-pid, sig) } }

    /// Freeze or thaw; also remembered, so a pane that starts or restarts while hidden starts frozen.
    func setFrozen(_ on: Bool) {
        guard animated, on != frozen else { return }
        frozen = on
        guard pid > 0 else { return }
        let sig = on ? SIGSTOP : SIGCONT
        kill(-pid, sig)
        kill(pid, sig)   // the child may not have made its own group yet
    }

    /// Called by the owner once the page has taken `pending`.
    func drained() {
        if paused, let reader { paused = false; reader.resume() }
    }

    private func spawn() {
        runs += 1
        started = Date()
        let script = runs == 1 ? first : again
        let root = FileManager.default.homeDirectoryForCurrentUser.path

        // Everything the child needs is built before fork(): after it, only async-signal-safe calls.
        var env = ProcessInfo.processInfo.environment
        for key in ["DECK_QUIET", "DECK_SNAPSHOT", "XPC_SERVICE_NAME", "XPC_FLAGS", "__CFBundleIdentifier"] { env[key] = nil }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "CyberDeck"
        env["CYBERDECK_PANE"] = id
        if env["LANG"]?.contains("UTF-8") != true { env["LANG"] = "en_US.UTF-8" } // btop needs a UTF-8 locale
        env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        env["SHELL"] = env["SHELL"] ?? "/bin/zsh"
        let argv = ["/bin/zsh", "-c", script]
        let envp = env.map { "\($0.key)=\($0.value)" }
        let cArgv = cStrings(argv), cEnv = cStrings(envp)
        let cwd = strdup(root)!
        defer { free(cwd); freeAll(cArgv, argv.count); freeAll(cEnv, envp.count) }
        var empty = sigset_t()
        sigemptyset(&empty)

        var fd: Int32 = -1
        let child = forkpty(&fd, nil, nil, &size)
        if child == 0 {
            for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGPIPE, SIGCHLD, SIGTSTP, SIGTTIN, SIGTTOU] { signal(sig, SIG_DFL) }
            sigprocmask(SIG_SETMASK, &empty, nil)
            var other: Int32 = 3
            while other < 4096 { close(other); other += 1 }
            chdir(cwd)
            execve("/bin/zsh", cArgv, cEnv)
            _exit(127)
        }
        guard child > 0 else { NSLog("cyberdeck: pane %@ could not start (%d)", id, errno); return }
        pid = child
        master = fd
        if frozen { kill(child, SIGSTOP) }   // started while hidden: wait until it shows
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        reader.setEventHandler { [weak self] in self?.readAvailable() }
        reader.setCancelHandler { close(fd) }
        reader.resume()
        self.reader = reader

        let watch = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .main)
        watch.setEventHandler { [weak self] in self?.exited() }
        watch.resume()
        exitWatch = watch
    }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(master, &buf, buf.count)
            if n > 0 {
                pending.append(contentsOf: buf[0..<n])
                if !animated {
                    history.append(contentsOf: buf[0..<n])
                    if history.count > 196_608 { history.removeFirst(history.count - 131_072) }
                }
                if pending.count > 524_288, let reader, !paused { // page is behind: let the program wait
                    paused = true
                    reader.suspend()
                    break
                }
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break // EAGAIN, or EIO once the program has gone
            }
        }
        onOutput?()
    }

    private func exited() {
        var status: Int32 = 0
        waitpid(pid, &status, WNOHANG)
        exitWatch?.cancel(); exitWatch = nil
        readAvailable()
        if paused, let reader { paused = false; reader.resume() }
        reader?.cancel(); reader = nil
        master = -1
        pid = 0
        let quick = Date().timeIntervalSince(started) < 5
        pending.append(contentsOf: Array("\r\n\u{1b}[90m[ \(id) ended — restarting ]\u{1b}[0m\r\n".utf8))
        onOutput?()
        DispatchQueue.main.asyncAfter(deadline: .now() + (quick ? 30 : 1.5)) { [weak self] in
            guard let self, !self.running else { return }
            self.spawn()
        }
    }

    func stop() {
        signalGroup(SIGCONT)
        signalGroup(SIGHUP)
    }

    private func cStrings(_ list: [String]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
        let out = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: list.count + 1)
        for (i, s) in list.enumerated() { out[i] = strdup(s) }
        out[list.count] = nil
        return out
    }

    private func freeAll(_ p: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>, _ count: Int) {
        for i in 0..<count { free(p[i]) }
        p.deallocate()
    }
}

/// The four panes. The page can only name these ids; it never chooses what runs.
func makePanes() -> [String: Pane] {
    let root = "$HOME/.cyberdeck"
    func tool(_ name: String, _ run: String) -> String {
        "command -v \(name) >/dev/null || { printf '\\e[90m%s is not installed — brew install %s\\e[0m\\n' \(name) \(name); exec sleep 2147483647; }; exec \(run)"
    }
    let panes = [
        Pane(id: "btop", animated: true, first: tool("btop", "btop")),
        Pane(id: "matrix", animated: true, first: tool("cmatrix", "cmatrix -b -u 5 -C magenta")),
        Pane(id: "netwatch", animated: true, first: "exec python3 \"\(root)/bin/netwatch.py\""),
        Pane(id: "console", animated: false, first: "exec \"\(root)/bin/boot_console.sh\"", again: "exec zsh -l"),
    ]
    return Dictionary(uniqueKeysWithValues: panes.map { ($0.id, $0) })
}

final class PanelWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class DeckView: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private let url: URL
    private let rect: NSRect
    private var window: PanelWindow!
    private var web: WKWebView!
    private var dashLive = true
    private var termLive = true
    private let panes = makePanes()
    private var flushQueued = false
    private var flushing = false
    private var ticker: Timer?
    private var sigterm: DispatchSourceSignal?
    private let snapshot = ProcessInfo.processInfo.environment["DECK_SNAPSHOT"]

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

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "deck")
        web = WKWebView(frame: NSRect(origin: .zero, size: frame.size), configuration: config)
        web.autoresizingMask = [.width, .height]
        web.navigationDelegate = self
        web.uiDelegate = self
        web.setValue(false, forKey: "drawsBackground") // no bright flash before the page paints
        window.contentView = web
        web.load(URLRequest(url: url))

        for pane in panes.values { pane.onOutput = { [weak self] in self?.queueFlush() } }
        startWatching()
        if let snapshot { takeSnapshot(to: snapshot) } else { showOnDesktopSpace() }
    }

    // A new window lands on whatever Space is active. If that is a full-screen app's Space, hold the
    // window back until the user is on a regular desktop Space, so the deck lives on the desktop.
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

    /// Developer check: DECK_SNAPSHOT=/path.png renders the deck, saves a picture and quits.
    private func takeSnapshot(to path: String) {
        // render as if on screen even when another Space is active (test only, private WebKit switch)
        if web.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) {
            web.setValue(false, forKey: "windowOcclusionDetectionEnabled")
        }
        window.orderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [weak self] in
            let probe = """
            JSON.stringify(Object.entries(window.deckPanes||{}).map(([id,p])=>{const b=p.term.buffer.active;let t=[];
            for(let i=0;i<b.length&&t.length<3;i++){const l=b.getLine(i).translateToString(true).trim();if(l)t.push(l.slice(0,60));}
            const r=p.term.element.querySelector('.xterm-rows');return {id,canv:p.term.element.querySelectorAll('canvas').length,dom:r?r.textContent.trim().slice(0,40):null,h:p.term.element.getBoundingClientRect().height,text:t.slice(0,1)};}).concat([{vis:document.visibilityState,cls:document.documentElement.className}]))
            """
            self?.web.evaluateJavaScript(probe) { result, error in
                FileHandle.standardError.write("probe: \(result ?? "nil") \(error.map { "\($0)" } ?? "")\n".data(using: .utf8)!)
            }
            self?.web.takeSnapshot(with: nil) { image, _ in
                if let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                }
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: terminal bridge

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        // only the deck page itself, served by our own local server, may drive the panes
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, origin.host == url.host, origin.port == (url.port ?? 80),
              let body = message.body as? [String: Any], let op = body["op"] as? String,
              let id = body["id"] as? String, let pane = panes[id] else { return }
        let cols = (body["cols"] as? NSNumber)?.intValue ?? 80
        let rows = (body["rows"] as? NSNumber)?.intValue ?? 24
        switch op {
        case "open": pane.attach(cols: cols, rows: rows)
        case "resize": pane.resize(cols: cols, rows: rows)
        case "input": if let data = body["data"] as? String { pane.input(data) }
        default: break
        }
    }

    private func queueFlush() {
        guard !flushQueued else { return }
        flushQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in
            self?.flushQueued = false
            self?.flush()
        }
    }

    /// Hands buffered output to the page, one evaluateJavaScript in flight at a time.
    private func flush() {
        guard !flushing else { return }
        var script = ""
        var sent: [Pane] = []
        for pane in panes.values where !pane.pending.isEmpty {
            script += "deckTerm.write(\"\(pane.id)\",\"\(Data(pane.pending).base64EncodedString())\");"
            pane.pending.removeAll(keepingCapacity: true)
            sent.append(pane)
        }
        guard !script.isEmpty else { return }
        flushing = true
        web.evaluateJavaScript("window.deckTerm&&(()=>{\(script)})()") { [weak self] _, _ in
            guard let self else { return }
            self.flushing = false
            sent.forEach { $0.drained() }
            if self.panes.values.contains(where: { !$0.pending.isEmpty }) { self.queueFlush() }
        }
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

        // never leave the panes frozen or orphaned behind us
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
        guard snapshot == nil else { return }
        // no .excludeDesktopElements: the deck itself lives at desktop level and must stay in the list
        let off = Visibility.screenOff()
        let list = off ? [] : (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [[String: Any]] ?? [])
        let me = CGWindowID(window.windowNumber)
        let dash = !off && Visibility.isVisible(me, in: list) { r in
            CGRect(x: r.minX, y: r.minY, width: r.width * dashFraction, height: r.height)
        }
        let term = !off && Visibility.isVisible(me, in: list) { r in
            CGRect(x: r.minX + r.width * dashFraction, y: r.minY, width: r.width * (1 - dashFraction), height: r.height)
        }
        if dash != dashLive || term != termLive {
            if term != termLive {
                NSLog("cyberdeck: panes %@", term ? "live" : "frozen")
                for pane in panes.values { pane.setFrozen(!term) }
            }
            if dash != dashLive { NSLog("cyberdeck: dashboard %@", dash ? "live" : "asleep") }
            dashLive = dash
            termLive = term
            pushLive()
        }
    }

    private func pushLive() {
        web.evaluateJavaScript("window.deckSetLive && deckSetLive(\(dashLive), \(termLive))", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { pushLive() }

    func applicationWillTerminate(_ note: Notification) {
        panes.values.forEach { $0.stop() }
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let menu = NSMenu()
        menu.addItem(withTitle: "Reload", action: #selector(reload), keyEquivalent: "r").target = self
        menu.addItem(withTitle: "Quit CyberDeck", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = menu
        // copy / paste / select all reach the terminals only through an Edit menu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }

    @objc private func reload() { web.reload() }

    // Keep the deck in this window; send every other site to the real browser.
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
    : NSRect(x: 0, y: NSScreen.screens.first.map { $0.frame.height - screen.maxY } ?? 0, width: screen.width, height: screen.height)
let url = URL(string: args.count > 4 ? args[4] : "http://127.0.0.1:7777/deck.html")!

let app = NSApplication.shared
app.setActivationPolicy(.accessory) // no Dock icon: it behaves like part of the desktop
let delegate = DeckView(url: url, topLeft: rect)
app.delegate = delegate
app.run()
