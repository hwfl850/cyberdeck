// CyberDeck Sync — caches photos of one person (Photos › People) and their unread iMessages
// for the dashboard's memory-bank and comms widgets.
//
// It is its own tiny app bundle so that Full Disk Access can be granted to *it* alone, rather
// than to Terminal or Python (which would hand every script you run the same access).
// Launched by the LaunchAgent com.cyberdeck.sync. Everything stays on this Mac:
//   ~/.cyberdeck/cache/friend.json     unread messages + photo list (mode 600)
//   ~/.cyberdeck/cache/photos/*.jpg    resized photo copies
// The person comes from `friend=<first name>` in ~/.cyberdeck/config.
// Usage: CyberDeckSync [--once | --ask]
//   --ask  shows a small window with a draggable icon for granting Full Disk Access (macOS has no
//          yes/no prompt for it), and closes itself once access works.
//
// Power: Messages is re-queried only when chat.db actually changed (checked every 15 s with a
// stat call), and Photos every 5 minutes (one query; only new photos get converted).

import AppKit
import Foundation
import SQLite3

let home = FileManager.default.homeDirectoryForCurrentUser
let root = home.appendingPathComponent(".cyberdeck")
let cache = root.appendingPathComponent("cache")
let photoDir = cache.appendingPathComponent("photos")
let library = home.appendingPathComponent("Pictures/Photos Library.photoslibrary")
let chatDB = home.appendingPathComponent("Library/Messages/chat.db")
let appleEpoch = 978_307_200.0  // 2001-01-01 in unix time
let msgInterval: TimeInterval = 15, photoInterval: TimeInterval = 300
let maxPhotos = 500

// MARK: - SQLite (read-only)

struct DBError: Error, CustomStringConvertible { let description: String }

final class DB {
    private var handle: OpaquePointer?

    init(_ url: URL) throws {
        let uri = "file:\(url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path)?mode=ro"
        let rc = sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database file"
            sqlite3_close(handle)
            throw DBError(description: msg)
        }
        sqlite3_busy_timeout(handle, 5000)
    }

    deinit { sqlite3_close(handle) }

    enum Value { case int(Int64), real(Double), text(String), blob(Data), null }

    /// Runs a query with positional parameters and returns every row.
    func rows(_ sql: String, _ params: [Any] = []) throws -> [[Value]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DBError(description: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case let v as Int: sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Int64: sqlite3_bind_int64(stmt, idx, v)
            case let v as Double: sqlite3_bind_double(stmt, idx, v)
            case let v as String: sqlite3_bind_text(stmt, idx, v, -1, transient)
            default: sqlite3_bind_null(stmt, idx)
            }
        }
        var out: [[Value]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw DBError(description: String(cString: sqlite3_errmsg(handle))) }
            out.append((0..<sqlite3_column_count(stmt)).map { column(stmt, $0) })
        }
        return out
    }

    private func column(_ stmt: OpaquePointer?, _ i: Int32) -> Value {
        switch sqlite3_column_type(stmt, i) {
        case SQLITE_INTEGER: return .int(sqlite3_column_int64(stmt, i))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(stmt, i))
        case SQLITE_TEXT: return .text(String(cString: sqlite3_column_text(stmt, i)))
        case SQLITE_BLOB:
            let n = Int(sqlite3_column_bytes(stmt, i))
            guard n > 0, let p = sqlite3_column_blob(stmt, i) else { return .blob(Data()) }
            return .blob(Data(bytes: p, count: n))
        default: return .null
        }
    }
}

extension DB.Value {
    var int: Int64? { if case .int(let v) = self { return v }; if case .real(let v) = self { return Int64(v) }; return nil }
    var double: Double? { if case .real(let v) = self { return v }; if case .int(let v) = self { return Double(v) }; return nil }
    var text: String? { if case .text(let v) = self { return v }; return nil }
    var blob: Data? { if case .blob(let v) = self { return v }; return nil }
}

// MARK: - helpers

func friendName() -> String {
    let cfg = (try? String(contentsOf: root.appendingPathComponent("config"), encoding: .utf8)) ?? ""
    for line in cfg.split(separator: "\n") where line.hasPrefix("friend=") {
        return line.dropFirst("friend=".count).trimmingCharacters(in: .whitespaces)
    }
    return ""
}

func digitsOnly(_ s: String) -> String { s.filter(\.isASCII).filter(\.isNumber) }

func last10(_ s: String) -> String { String(digitsOnly(s).suffix(10)) }

func prefixScalars(_ s: String, _ n: Int) -> String {
    var v = String.UnicodeScalarView()
    v.append(contentsOf: s.unicodeScalars.prefix(n))
    return String(v)
}

func writeJSON(_ object: Any, to url: URL) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    let tmp = url.deletingPathExtension().appendingPathExtension("tmp")
    FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
    _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

func mtime(_ url: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
}

// MARK: - photos

struct Photo {
    let file: String, taken: Double, fx: Double, fy: Double, fs: Double
    var json: [String: Any] { ["file": file, "taken": taken, "fx": fx, "fy": fy, "fs": fs] }
}

func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

/// Focal point (0..1, top-left origin) = centre of all faces in the shot, plus the group's span.
func focus(_ faces: [(Double, Double, Double)]) -> (Double, Double, Double) {
    guard !faces.isEmpty else { return (0.5, 0.45, 0.3) }
    let xs = faces.map(\.0), ys = faces.map(\.1)
    let pad = faces.map(\.2).max()!
    let span = max(xs.max()! - xs.min()!, ys.max()! - ys.min()!) + pad
    return (round3(xs.reduce(0, +) / Double(xs.count)), round3(ys.reduce(0, +) / Double(ys.count)), round3(min(1, span)))
}

func syncPhotos(_ name: String) throws -> [Photo] {
    let db = try DB(library.appendingPathComponent("database/Photos.sqlite"))
    // Every People entry with this name: Photos sometimes splits or re-creates a person while merging.
    let people = try db.rows("SELECT Z_PK FROM ZPERSON WHERE ZDISPLAYNAME = ? OR ZFULLNAME LIKE ?", [name, "\(name)%"])
        .compactMap { $0.first?.int }
    guard !people.isEmpty else { return [] }
    let who = Array(repeating: "?", count: people.count).joined(separator: ",")
    let assets = try db.rows(
        """
        SELECT a.ZUUID, a.ZDIRECTORY, a.ZFILENAME, a.ZDATECREATED
        FROM ZDETECTEDFACE f JOIN ZASSET a ON a.Z_PK = f.ZASSETFORFACE
        WHERE f.ZPERSONFORFACE IN (\(who)) AND a.ZTRASHEDSTATE = 0 AND a.ZHIDDEN = 0 AND a.ZKIND = 0
          AND a.ZKINDSUBTYPE != 10 AND COALESCE(a.ZISDETECTEDSCREENSHOT, 0) = 0
        GROUP BY a.Z_PK ORDER BY a.ZDATECREATED DESC LIMIT ?
        """, people.map { $0 as Any } + [maxPhotos])
    let uuids = assets.compactMap { $0[0].text }
    var faces: [String: [(Double, Double, Double)]] = [:]
    if !uuids.isEmpty {
        let marks = Array(repeating: "?", count: uuids.count).joined(separator: ",")
        for r in try db.rows(
            """
            SELECT a.ZUUID, f.ZCENTERX, f.ZCENTERY, f.ZSIZE FROM ZDETECTEDFACE f JOIN ZASSET a ON a.Z_PK = f.ZASSETFORFACE
            WHERE a.ZUUID IN (\(marks)) AND f.ZCENTERX > 0 AND COALESCE(f.ZHIDDEN, 0) = 0
            """, uuids) {
            guard let uuid = r[0].text, let cx = r[1].double, let cy = r[2].double else { continue }
            let size = r[3].double ?? 0
            faces[uuid, default: []].append((cx, 1 - cy, size == 0 ? 0.05 : size))  // Photos uses a bottom-left origin
        }
    }
    let fm = FileManager.default
    try fm.createDirectory(at: photoDir, withIntermediateDirectories: true)
    var photos: [Photo] = []
    for r in assets {
        guard let uuid = r[0].text, !uuid.isEmpty else { continue }
        let out = photoDir.appendingPathComponent("\(uuid).jpg")
        if !fm.fileExists(atPath: out.path) {
            guard let src = photoSource(uuid: uuid, directory: r[1].text ?? "", filename: r[2].text ?? "") else {
                continue  // only in iCloud, not on this Mac
            }
            resize(src, to: out)
            if !fm.fileExists(atPath: out.path) { continue }
        }
        let f = focus(faces[uuid] ?? [])
        photos.append(Photo(file: out.lastPathComponent, taken: (r[3].double ?? 0) + appleEpoch, fx: f.0, fy: f.1, fs: f.2))
    }
    let keep = Set(photos.map(\.file))
    for stale in (try? fm.contentsOfDirectory(atPath: photoDir.path)) ?? [] where stale.hasSuffix(".jpg") && !keep.contains(stale) {
        try? fm.removeItem(at: photoDir.appendingPathComponent(stale))
    }
    return photos
}

func photoSource(uuid: String, directory: String, filename: String) -> String? {
    let derivDir = library.appendingPathComponent("resources/derivatives/\(uuid.prefix(1))")
    let derivs = ((try? FileManager.default.contentsOfDirectory(atPath: derivDir.path)) ?? [])
        .filter { $0.hasPrefix("\(uuid)_1_") && $0.hasSuffix(".jpeg") }.sorted()
    if let d = derivs.first { return derivDir.appendingPathComponent(d).path }
    let original = library.appendingPathComponent("originals/\(directory)/\(filename)")
    var isDir: ObjCBool = false
    return (!filename.isEmpty && FileManager.default.fileExists(atPath: original.path, isDirectory: &isDir) && !isDir.boolValue)
        ? original.path : nil
}

/// Same conversion as before (`sips`), so cached photos look identical. Runs only for new photos.
func resize(_ src: String, to out: URL) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    p.arguments = ["-s", "format", "jpeg", "-Z", "1100", src, "--out", out.path]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return }
    let deadline = Date().addingTimeInterval(30)
    while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    if p.isRunning { p.terminate() }
}

// MARK: - messages

func contactDigits(_ name: String) -> Set<String> {
    var nums = Set<String>()
    let base = home.appendingPathComponent("Library/Application Support/AddressBook")
    guard let walker = FileManager.default.enumerator(atPath: base.path) else { return nums }
    for case let rel as String in walker where rel.hasSuffix("AddressBook-v22.abcddb") {
        guard let db = try? DB(base.appendingPathComponent(rel)),
              let rows = try? db.rows(
                """
                SELECT p.ZFULLNUMBER FROM ZABCDPHONENUMBER p JOIN ZABCDRECORD r ON r.Z_PK = p.ZOWNER
                WHERE r.ZFIRSTNAME = ? OR r.ZNICKNAME = ?
                """, [name, name]) else { continue }
        for r in rows {
            let d = digitsOnly(r[0].text ?? "")
            if d.count >= 7 { nums.insert(String(d.suffix(10))) }
        }
    }
    return nums
}

/// Messages on recent macOS store text in attributedBody (typedstream) instead of `text`.
func decodeBody(_ text: String?, _ blob: Data?) -> String {
    var out = ""
    if let text, !text.isEmpty {
        out = text
    } else if let blob, let r = blob.range(of: Data("NSString".utf8)) {
        var content = [UInt8](blob[r.upperBound...].dropFirst(5))
        if content.first == 0x81, content.count >= 3 {
            let length = Int(content[1]) | Int(content[2]) << 8
            content = Array(content.dropFirst(3).prefix(length))
        } else {
            let length = Int(content.first ?? 0)
            content = Array(content.dropFirst(1).prefix(length))
        }
        out = String(decoding: content, as: UTF8.self).replacingOccurrences(of: "\u{FFFD}", with: "")
    }
    out = out.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    return out.isEmpty ? "[attachment]" : out
}

func toUnix(_ apple: Int64?) -> Double {
    guard let apple, apple != 0 else { return 0 }
    return (apple > 1_000_000_000_000 ? Double(apple) / 1e9 : Double(apple)) + appleEpoch
}

func readMessages(_ name: String, _ digits: Set<String>) throws -> [String: Any] {
    let db = try DB(chatDB)
    let handles: [Int64] = try db.rows("SELECT ROWID, id FROM handle").compactMap { r in
        guard let id = r[0].int, digits.contains(last10(r[1].text ?? "")) else { return nil }
        return id
    }
    guard !handles.isEmpty else {
        return ["ok": true, "name": name, "unread": 0, "messages": [], "last": NSNull()]
    }
    let marks = Array(repeating: "?", count: handles.count).joined(separator: ",")
    let base = """
        FROM message m WHERE m.handle_id IN (\(marks)) AND m.is_from_me = 0
        AND m.associated_message_type = 0 AND m.item_type = 0
        """
    let cutoff = Int64((Date().timeIntervalSince1970 - appleEpoch - 30 * 86400) * 1e9)  // ignore stale >30d "unread"
    let hp: [Any] = handles
    let unread = try db.rows(
        "SELECT m.text, m.attributedBody, m.date \(base) AND m.is_read = 0 AND m.date > ? ORDER BY m.date DESC LIMIT 6",
        hp + [cutoff])
    let count = try db.rows("SELECT COUNT(*) \(base) AND m.is_read = 0 AND m.date > ?", hp + [cutoff]).first?.first?.int ?? 0
    let last = try db.rows("SELECT m.text, m.attributedBody, m.date \(base) ORDER BY m.date DESC LIMIT 1", hp).first
    let bubble = { (r: [DB.Value]) -> [String: Any] in
        ["text": prefixScalars(decodeBody(r[0].text, r[1].blob), 220), "ts": toUnix(r[2].int)]
    }
    return [
        "ok": true, "name": name, "unread": count,
        "messages": unread.map(bubble),
        "last": last.map(bubble) ?? NSNull(),
    ]
}


// MARK: - Full Disk Access helper window (--ask)

func hasAccess() -> Bool { (try? DB(chatDB).rows("SELECT 1 FROM handle LIMIT 1")) != nil }

/// The app icon; dragging it drops this app's bundle onto the Full Disk Access list.
final class DragIcon: NSImageView, NSDraggingSource {
    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { .copy }
}

final class AskPanel: NSObject, NSApplicationDelegate {
    private var window: NSPanel!
    private let status = NSTextField(labelWithString: "Waiting for access…")

    static func run() -> Never {
        let app = NSApplication.shared
        let delegate = AskPanel()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        exit(0)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        if hasAccess() { done(); return }
        openSettings()
        build()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            if hasAccess() { self?.done() }
        }
    }

    private func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!)
    }

    private func label(_ text: String, size: CGFloat, color: NSColor, bold: Bool = false) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
        l.textColor = color
        l.alignment = .center
        return l
    }

    private func build() {
        let cyan = NSColor(srgbRed: 0, green: 0.94, blue: 1, alpha: 1)
        let magenta = NSColor(srgbRed: 1, green: 0.17, blue: 0.84, alpha: 1)
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 330),
                         styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: false)
        window.title = "CyberDeck Sync"
        window.level = .floating
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.backgroundColor = .black
        window.appearance = NSAppearance(named: .darkAqua)

        let icon = DragIcon()
        icon.image = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 96), icon.heightAnchor.constraint(equalToConstant: 96)])

        status.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        status.textColor = .secondaryLabelColor
        let reopen = NSButton(title: "Open Settings again", target: self, action: #selector(reopenSettings))
        reopen.bezelStyle = .rounded

        let stack = NSStackView(views: [
            label("GRANT FULL DISK ACCESS", size: 13, color: cyan, bold: true),
            icon,
            label("Drag this icon into the Full Disk Access list in System Settings, then make sure its switch is on.",
                  size: 11, color: .white),
            label("Only this helper gets access. It reads one contact's unread messages + photos, locally.",
                  size: 10, color: magenta),
            status, reopen,
        ])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        window.contentView = stack

        if let screen = NSScreen.main?.visibleFrame {  // right side, so it sits beside the Settings window
            window.setFrameOrigin(NSPoint(x: screen.maxX - 340 - 40, y: screen.midY - 165))
        }
        window.orderFrontRegardless()
    }

    @objc private func reopenSettings() { openSettings() }

    private func done() {
        status.stringValue = "✓ Access granted — messages are syncing"
        status.textColor = NSColor(srgbRed: 0.2, green: 1, blue: 0.5, alpha: 1)
        let restart = Process()  // the background sync picks the new access up straight away
        restart.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        restart.arguments = ["kickstart", "-k", "gui/\(getuid())/com.cyberdeck.sync"]
        try? restart.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + (window == nil ? 0 : 2.5)) { NSApp.terminate(nil) }
    }
}

// MARK: - main loop

var state: [String: Any] = [:]

func cycle(_ name: String, _ digits: Set<String>, messages: Bool, photos: Bool) {
    if messages {
        do {
            state.merge(try readMessages(name, digits)) { $1 }
            state["error"] = nil
        } catch {
            state.merge(["ok": false,
                         "error": "messages unavailable (\(error)); grant CyberDeck Sync Full Disk Access"]) { $1 }
        }
    }
    if photos {
        do {
            state["photos"] = try syncPhotos(name).map(\.json)
            state["photo_error"] = nil
        } catch {
            if state["photos"] == nil { state["photos"] = [] }
            state["photo_error"] = "\(error)"
        }
    }
    state["updated"] = Date().timeIntervalSince1970
    writeJSON(state, to: cache.appendingPathComponent("friend.json"))
}

func main() {
    try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let once = CommandLine.arguments.contains("--once")
    let name = friendName()
    state = ["name": name, "photos": []]
    guard !name.isEmpty else {
        state.merge(["ok": false, "error": "no contact set — add friend=<first name> to ~/.cyberdeck/config"]) { $1 }
        writeJSON(state, to: cache.appendingPathComponent("friend.json"))
        if once { return }
        // Wait for the config to change instead of spinning; launchd restarts us when we exit.
        Thread.sleep(forTimeInterval: 60)
        exit(0)
    }
    var digits = contactDigits(name)
    var lastPhotos = Date.distantPast
    var lastSeen: [Date?] = []
    while true {
        let now = Date()
        let doPhotos = now.timeIntervalSince(lastPhotos) > photoInterval
        // chat.db is written via its WAL; when neither file changed there is nothing new to read.
        let seen = [mtime(chatDB), mtime(URL(fileURLWithPath: chatDB.path + "-wal"))]
        let failing = (state["ok"] as? Bool) == false
        let doMessages = seen != lastSeen || failing || doPhotos
        if digits.isEmpty && failing { digits = contactDigits(name) }  // contacts were unreadable before access was granted
        if doMessages || doPhotos {
            cycle(name, digits, messages: doMessages, photos: doPhotos)
            lastSeen = (state["ok"] as? Bool) == true ? seen : []
        }
        if doPhotos { lastPhotos = now }
        if once { break }
        Thread.sleep(forTimeInterval: msgInterval)
    }
}

// Opened as an app (Finder, or Settings' "Quit & Reopen") rather than by its LaunchAgent: show the
// access window, which quits at once when access already works, instead of a second sync loop.
let byAgent = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "com.cyberdeck.sync"
if CommandLine.arguments.contains("--ask") || (!byAgent && !CommandLine.arguments.contains("--once")) { AskPanel.run() }
main()
