// CyberDeck.app: installer + launcher.
//
//   open CyberDeck.app             first run / newer version / Option held: setup walkthrough
//                                  otherwise: run the login sequence (launcher.scpt) and quit
//   CyberDeck --setup              force the walkthrough
//   CyberDeck --install-to <dir> [--no-agents] [--no-zshrc] [--friend NAME] [--voice on|off] [--autoboot on|off]
//                                  headless install (for testing). A <dir> other than ~/.cyberdeck never
//                                  touches LaunchAgents or ~/.zshrc.
//   CYBERDECK_ROOT=<dir>           use <dir> instead of ~/.cyberdeck (same rule: no agents, no zshrc)
//   CYBERDECK_STEP=<0-4>           open the walkthrough on one screen (testing aid)
import AppKit
import SwiftUI

let args = Array(CommandLine.arguments.dropFirst())

func value(after flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func onOff(_ flag: String) -> Bool? {
    value(after: flag).map { ["on", "yes", "true", "1"].contains($0.lowercased()) }
}

// MARK: headless install

if let dir = value(after: "--install-to") {
    var o = InstallOptions()
    o.root = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    o.agents = !args.contains("--no-agents")
    o.zshrc = !args.contains("--no-zshrc")
    o.friend = value(after: "--friend")
    o.voice = onOff("--voice")
    o.autoboot = onOff("--autoboot")
    do {
        try Installer.install(o) { print("cyberdeck: \($0)") }
        exit(0)
    } catch {
        FileHandle.standardError.write("cyberdeck: install failed: \(error.localizedDescription)\n".data(using: .utf8)!)
        exit(1)
    }
}

if args.contains("--version") {
    print(Paths.bundledVersion)
    exit(0)
}

// MARK: app

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private let root = Paths.root

    var needsSetup: Bool {
        if args.contains("--setup") || ProcessInfo.processInfo.environment["CYBERDECK_SETUP"] == "1" { return true }
        if NSEvent.modifierFlags.contains(.option) { return true }
        guard let installed = Paths.installedVersion(root) else { return true }
        return versionIsNewer(Paths.bundledVersion, than: installed)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        if needsSetup {
            showWizard()
        } else {
            // Normal open: no window, run the boot sequence, quit.
            let root = self.root
            DispatchQueue.global(qos: .userInitiated).async {
                Booter.boot(root)
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        }
    }

    private func showWizard() {
        NSApp.setActivationPolicy(.regular)
        buildMenu()
        var o = InstallOptions()
        o.root = root
        let model = WizardModel(options: o)
        let host = NSHostingView(rootView: WizardView(model: model))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
                         styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.title = "CyberDeck Setup"
        w.isMovableByWindowBackground = true
        w.backgroundColor = .black
        w.appearance = NSAppearance(named: .darkAqua)
        w.contentView = host
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
        FileHandle.standardError.write("cyberdeck: setup window \(w.windowNumber) pid \(getpid())\n".data(using: .utf8)!)
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit CyberDeck", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { window != nil }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)  // Info.plist has LSUIElement: no Dock icon unless the walkthrough shows
let delegate = AppDelegate()
app.delegate = delegate
app.run()
