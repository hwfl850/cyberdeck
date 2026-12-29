// Installs the bundled payload into ~/.cyberdeck (or a test root), writes config + LaunchAgents,
// and runs the boot sequence. Idempotent: config values and the private cache are kept.
import AppKit
import Foundation

// MARK: - paths

enum Paths {
    static let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    static let defaultRoot = home.appendingPathComponent(".cyberdeck", isDirectory: true)
    static let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)

    /// `CYBERDECK_ROOT` (for testing) or ~/.cyberdeck.
    static var root: URL {
        if let env = ProcessInfo.processInfo.environment["CYBERDECK_ROOT"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        return defaultRoot
    }

    static func isDefault(_ root: URL) -> Bool {
        root.standardizedFileURL.resolvingSymlinksInPath().path
            == defaultRoot.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static var bundle: URL { Bundle.main.bundleURL }
    static var payload: URL { Bundle.main.resourceURL!.appendingPathComponent("payload", isDirectory: true) }
    static var helpers: URL { bundle.appendingPathComponent("Contents/Helpers", isDirectory: true) }

    static var bundledVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static func installedVersion(_ root: URL) -> String? {
        let marker = root.appendingPathComponent("state/installed")
        guard let raw = try? String(contentsOf: marker, encoding: .utf8) else { return nil }
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? "0" : v
    }
}

/// "1.2.10" > "1.2.9"
func versionIsNewer(_ a: String, than b: String) -> Bool {
    let pa = a.split(separator: ".").map { Int($0) ?? 0 }, pb = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(pa.count, pb.count) {
        let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
        if x != y { return x > y }
    }
    return false
}

// MARK: - processes

@discardableResult
func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

let uid = getuid()

// MARK: - config (key=value lines)

enum Config {
    static func read(_ root: URL) -> [String: String] {
        let raw = (try? String(contentsOf: root.appendingPathComponent("config"), encoding: .utf8)) ?? ""
        var out: [String: String] = [:]
        for line in raw.split(separator: "\n") where !line.hasPrefix("#") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            out[String(line[..<eq]).trimmingCharacters(in: .whitespaces)] =
                String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    /// Replaces the given keys in place, appends new ones, keeps every other line untouched.
    static func update(_ root: URL, _ values: [(String, String)]) throws {
        let url = root.appendingPathComponent("config")
        let existing = try? String(contentsOf: url, encoding: .utf8)
        var lines = existing.map { $0.components(separatedBy: "\n") } ?? [
            "# CYBERDECK settings. Other keys you can add:",
            "#   tabs=https://github.com,https://news.ycombinator.com   Chrome tabs opened behind the dashboard",
            "#   chrome=off      never open Chrome",
            "#   dash=chrome     show the dashboard as a Chrome tab instead of the borderless window",
        ]
        if lines.last == "" { lines.removeLast() }
        for (key, value) in values {
            if let i = lines.firstIndex(where: { $0.hasPrefix(key + "=") }) {
                lines[i] = "\(key)=\(value)"
            } else {
                lines.append("\(key)=\(value)")
            }
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - installer

struct InstallOptions {
    var root: URL = Paths.root
    var agents = true
    var zshrc = true
    var friend: String?
    var voice: Bool?
    var autoboot: Bool?

    /// LaunchAgents and ~/.zshrc always point at ~/.cyberdeck, so a test root never touches them.
    var touchesSystem: Bool { Paths.isDefault(root) }
}

struct InstallError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum Installer {
    static let labels = ["com.cyberdeck.server", "com.cyberdeck.sync", "com.cyberdeck.boot"]
    static let obsolete = ["bin/friend_sync.py", "bin/deck_tmux.sh", "bin/profile_titles.py", "tmux.conf"]  // 1.1: no tmux

    static func install(_ o: InstallOptions, log: (String) -> Void = { _ in }) throws {
        let fm = FileManager.default
        let root = o.root
        for dir in ["", "bin", "state", "cache", "logs"] {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }

        // 1. scripts, web, wallpapers, zsh, profiles (merged over what is there; config/cache untouched)
        log("payload -> \(root.path)")
        try ditto(Paths.payload, root)
        for rel in obsolete { try? fm.removeItem(at: root.appendingPathComponent(rel)) }

        // 2. native helpers
        let helpers = Paths.helpers
        try copyFile(helpers.appendingPathComponent("setwall"), root.appendingPathComponent("bin/setwall"))
        let deckd = helpers.appendingPathComponent("deckd")
        let usesDeckd = fm.fileExists(atPath: deckd.path)
        if usesDeckd { try copyFile(deckd, root.appendingPathComponent("bin/deckd")) }
        log("server: \(usesDeckd ? "deckd (native)" : "deck_server.py (python3)")")
        try replaceApp(helpers.appendingPathComponent("DeckView.app"), root.appendingPathComponent("DeckView.app"))
        // Full Disk Access is tied to this exact binary: only replace it when it really changed.
        let sync = root.appendingPathComponent("CyberDeckSync.app")
        if sameApp(helpers.appendingPathComponent("CyberDeckSync.app"), sync) {
            log("CyberDeckSync.app unchanged (keeps its Full Disk Access)")
        } else {
            try replaceApp(helpers.appendingPathComponent("CyberDeckSync.app"), sync)
        }
        // 3. this app, so it keeps working after the download is deleted
        let me = root.appendingPathComponent("CyberDeck.app")
        if Paths.bundle.resolvingSymlinksInPath().path != me.resolvingSymlinksInPath().path {
            try replaceApp(Paths.bundle, me)
        }
        for rel in ["bin/boot_console.sh", "bin/boot_launch.sh", "bin/netwatch.py",
                    "bin/make_wallpapers.py", "bin/deck_server.py", "bin/setwall",
                    "bin/deckd", "uninstall.sh"] {
            let path = root.appendingPathComponent(rel).path
            if fm.fileExists(atPath: path) { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
        }
        let quarantined = ["CyberDeck.app", "DeckView.app", "CyberDeckSync.app", "bin"].map { root.appendingPathComponent($0).path }
        run("/usr/bin/xattr", ["-dr", "com.apple.quarantine"] + quarantined)

        // 4. config
        let current = Config.read(root)
        var values: [(String, String)] = []
        values.append(("voice", o.voice.map { $0 ? "on" : "off" } ?? current["voice"] ?? "on"))
        values.append(("autoboot", o.autoboot.map { $0 ? "on" : "off" } ?? current["autoboot"] ?? "on"))
        values.append(("friend", (o.friend ?? current["friend"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)))
        try Config.update(root, values)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.appendingPathComponent("config").path)
        log("config: " + values.map { "\($0.0)=\($0.1)" }.joined(separator: " "))

        // 5. the wallpaper to put back on uninstall (only the first time: later it would be ours)
        savePreviousWallpaper(root)

        // 6. login items + shell hook (real install only)
        if o.agents && o.touchesSystem {
            try installAgents(root, deckd: usesDeckd, log: log)
        } else {
            log("LaunchAgents: skipped")
        }
        if o.zshrc && o.touchesSystem {
            try addShellHook(log: log)
        } else {
            log("~/.zshrc: skipped")
        }

        // 7. marker
        try (Paths.bundledVersion + "\n").write(to: root.appendingPathComponent("state/installed"),
                                                atomically: true, encoding: .utf8)
        log("installed \(Paths.bundledVersion)")
    }

    // MARK: files

    private static func ditto(_ src: URL, _ dst: URL) throws {
        let r = run("/usr/bin/ditto", [src.path, dst.path])
        if r.status != 0 { throw InstallError(message: "copy failed: \(src.lastPathComponent): \(r.output)") }
    }

    private static func copyFile(_ src: URL, _ dst: URL) throws {
        try? FileManager.default.removeItem(at: dst)
        try ditto(src, dst)
    }

    private static func replaceApp(_ src: URL, _ dst: URL) throws {
        try? FileManager.default.removeItem(at: dst)
        try ditto(src, dst)
    }

    private static func sameApp(_ a: URL, _ b: URL) -> Bool {
        let fm = FileManager.default
        for rel in ["Contents/MacOS/CyberDeckSync", "Contents/Info.plist", "Contents/_CodeSignature/CodeResources"] {
            let pa = a.appendingPathComponent(rel).path, pb = b.appendingPathComponent(rel).path
            guard fm.fileExists(atPath: pb), fm.contentsEqual(atPath: pa, andPath: pb) else { return false }
        }
        return true
    }

    private static func savePreviousWallpaper(_ root: URL) {
        let file = root.appendingPathComponent("state/prev_wallpaper")
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        // Never record a CyberDeck wallpaper as "previous" (reinstall, or a test root next to a real install).
        let ours = [root.appendingPathComponent("wallpapers").path, Paths.defaultRoot.appendingPathComponent("wallpapers").path]
        let pics = NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0)?.path }
            .filter { pic in !ours.contains { pic.hasPrefix($0) } }
        guard !pics.isEmpty else { return }
        try? (pics.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    // MARK: launchd

    static func agentPlists(_ root: URL, deckd: Bool) -> [String: [String: Any]] {
        let logs = root.appendingPathComponent("logs")
        // Server: native deckd when the build bundled it, else the python fallback (see build.sh SERVER=).
        let server = deckd
            ? [root.appendingPathComponent("bin/deckd").path]
            : ["/usr/bin/python3", root.appendingPathComponent("bin/deck_server.py").path]
        return [
            "com.cyberdeck.boot": [
                "Label": "com.cyberdeck.boot",
                "ProgramArguments": ["/bin/zsh", root.appendingPathComponent("bin/boot_launch.sh").path],
                "RunAtLoad": true,
                "LimitLoadToSessionType": "Aqua",
                "StandardErrorPath": logs.appendingPathComponent("boot.err").path,
            ],
            "com.cyberdeck.server": [
                "Label": "com.cyberdeck.server",
                "ProgramArguments": server,
                "RunAtLoad": true,
                "KeepAlive": true,
                "ProcessType": "Background",
                "StandardErrorPath": logs.appendingPathComponent("server.err").path,
            ],
            "com.cyberdeck.sync": [
                "Label": "com.cyberdeck.sync",  // the helper checks XPC_SERVICE_NAME for exactly this label
                "ProgramArguments": [root.appendingPathComponent("CyberDeckSync.app/Contents/MacOS/CyberDeckSync").path],
                "RunAtLoad": true,
                "KeepAlive": true,
                "ThrottleInterval": 30,
                "ProcessType": "Background",
                "LimitLoadToSessionType": "Aqua",
                "StandardErrorPath": logs.appendingPathComponent("sync.err").path,
            ],
        ]
    }

    private static func installAgents(_ root: URL, deckd: Bool, log: (String) -> Void) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.launchAgents, withIntermediateDirectories: true)
        // Loading the boot agent runs it once right now; boot_launch.sh skips that run.
        fm.createFile(atPath: root.appendingPathComponent("state/skip_boot_once").path, contents: Data())
        for (label, dict) in agentPlists(root, deckd: deckd).sorted(by: { $0.key < $1.key }) {
            let url = Paths.launchAgents.appendingPathComponent("\(label).plist")
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: url, options: .atomic)
            run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
            var ok = false
            for attempt in 0..<5 {
                if run("/bin/launchctl", ["bootstrap", "gui/\(uid)", url.path]).status == 0 { ok = true; break }
                Thread.sleep(forTimeInterval: 0.4 * Double(attempt + 1))  // bootout finishes asynchronously
            }
            log("LaunchAgent \(label): \(ok ? "loaded" : "written (loads at next login)")")
        }
    }

    static func kickstartSync() {
        run("/bin/launchctl", ["kickstart", "-k", "gui/\(uid)/com.cyberdeck.sync"])
    }

    // MARK: zsh

    static let hookStart = "# >>> CYBERDECK >>>"

    private static func addShellHook(log: (String) -> Void) throws {
        let zshrc = Paths.home.appendingPathComponent(".zshrc")
        let current = (try? String(contentsOf: zshrc, encoding: .utf8)) ?? ""
        guard !current.contains(hookStart) else { log("~/.zshrc: hook already present"); return }
        let block = """

            \(hookStart)
            [ -f "$HOME/.cyberdeck/zsh/cyber.zsh" ] && source "$HOME/.cyberdeck/zsh/cyber.zsh"
            # <<< CYBERDECK <<<

            """
        let body = current.isEmpty || current.hasSuffix("\n") ? current : current + "\n"
        try (body + block).write(to: zshrc, atomically: true, encoding: .utf8)
        log("~/.zshrc: hook added")
    }
}

// MARK: - boot

enum Booter {
    /// Runs the installed login sequence and returns when it has finished (or after 3 minutes).
    static func boot(_ root: URL) {
        let compiled = root.appendingPathComponent("launcher.scpt")
        let script = FileManager.default.fileExists(atPath: compiled.path)
            ? compiled : root.appendingPathComponent("launcher.applescript")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = [script.path, root.path + "/"]
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { NSLog("cyberdeck: boot failed: \(error)"); return }
        let deadline = Date().addingTimeInterval(180)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
    }
}
