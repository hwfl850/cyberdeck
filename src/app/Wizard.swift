// The first-run walkthrough: Welcome → Tools → Personalise → (Permission) → Done.
import AppKit
import SwiftUI

enum Step: Int, CaseIterable {
    case welcome, tools, personal, permission, done

    var title: String {
        switch self {
        case .welcome: return "WELCOME"
        case .tools: return "TOOLS"
        case .personal: return "PERSONALISE"
        case .permission: return "PERMISSION"
        case .done: return "ONLINE"
        }
    }
}

final class WizardModel: ObservableObject {
    @Published var step: Step = .welcome { didSet { stepChanged() } }
    @Published var tools: [Tool] = Tools.check()
    @Published var name: String
    @Published var voice: Bool
    @Published var autoboot: Bool
    @Published var installing = false
    @Published var installError: String?
    @Published var accessGranted = false
    @Published var accessDetail = ""

    let options: InstallOptions
    private var timers: [Timer] = []

    init(options: InstallOptions) {
        self.options = options
        let cfg = Config.read(options.root)
        name = cfg["friend"] ?? ""
        voice = (cfg["voice"] ?? "on") == "on"
        autoboot = (cfg["autoboot"] ?? "on") == "on"
        if let raw = ProcessInfo.processInfo.environment["CYBERDECK_STEP"]?.lowercased(),
           let s = Int(raw).flatMap(Step.init(rawValue:)) ?? Step.allCases.first(where: { "\($0)" == raw }) {
            step = s  // testing aid: open straight onto one screen
            stepChanged()
        }
    }

    var friend: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var steps: [Step] { friend.isEmpty ? Step.allCases.filter { $0 != .permission } : Step.allCases }
    var missing: [Tool] { tools.filter { !$0.installed } }
    var root: URL { options.root }
    var syncApp: URL { root.appendingPathComponent("CyberDeckSync.app") }

    func back() {
        guard let i = steps.firstIndex(of: step), i > 0 else { return }
        step = steps[i - 1]
    }

    func next() {
        if step == .personal { install(); return }
        guard let i = steps.firstIndex(of: step), i + 1 < steps.count else { return }
        step = steps[i + 1]
    }

    // MARK: install (between Personalise and Permission)

    private func install() {
        installing = true
        installError = nil
        var o = options
        o.friend = friend
        o.voice = voice
        o.autoboot = autoboot
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: String?
            do {
                try Installer.install(o) { NSLog("cyberdeck: %@", $0) }
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async {
                self.installing = false
                if let failure { self.installError = failure; return }
                self.step = self.friend.isEmpty ? .done : .permission
            }
        }
    }

    // MARK: live polling per step

    private func stepChanged() {
        timers.forEach { $0.invalidate() }
        timers = []
        switch step {
        case .tools:
            tools = Tools.check()
            every(2) { [weak self] in self?.tools = Tools.check() }
        case .permission:
            checkAccess()
            every(3) { [weak self] in self?.checkAccess() }
            // the sync agent re-reads its permissions on restart: nudge it while we wait
            every(30) { [weak self] in
                guard let self, !self.accessGranted, self.options.touchesSystem, self.options.agents else { return }
                DispatchQueue.global().async { Installer.kickstartSync() }
            }
        default:
            break
        }
    }

    private func every(_ seconds: TimeInterval, _ fn: @escaping () -> Void) {
        let t = Timer(timeInterval: seconds, repeats: true) { _ in fn() }
        t.tolerance = seconds * 0.1
        RunLoop.main.add(t, forMode: .common)
        timers.append(t)
    }

    func checkAccess() {
        let url = root.appendingPathComponent("cache/friend.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            accessGranted = false
            accessDetail = "waiting for the helper's first report"
            return
        }
        accessGranted = (json["ok"] as? Bool) == true
        if accessGranted {
            let unread = json["unread"] as? Int ?? 0
            let photos = (json["photos"] as? [Any])?.count ?? 0
            accessDetail = "\(unread) unread · \(photos) photos linked"
        } else {
            accessDetail = "not granted yet"
        }
    }

    // MARK: actions

    func installTools() { Tools.openInstaller(tools) }

    /// Primary: the helper's own access window (draggable icon + it opens the Settings pane itself).
    func askForAccess() {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = ["--ask"]
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: syncApp, configuration: cfg) { _, error in
            if error != nil { DispatchQueue.main.async { self.openSettingsManually() } }
        }
    }

    func openSettingsManually() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
        NSWorkspace.shared.activateFileViewerSelecting([syncApp])
    }

    func launch() {
        let root = self.root
        NSApp.windows.forEach { $0.orderOut(nil) }
        DispatchQueue.global(qos: .userInitiated).async {
            Booter.boot(root)
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

// MARK: - shell

struct WizardView: View {
    @ObservedObject var model: WizardModel

    var body: some View {
        ZStack {
            Color.black
            RadialGradient(colors: [Deck.magenta.opacity(0.10), .clear], center: .topTrailing, startRadius: 10, endRadius: 420)
            RadialGradient(colors: [Deck.cyan.opacity(0.07), .clear], center: .bottomLeading, startRadius: 10, endRadius: 380)
            VStack(alignment: .leading, spacing: 0) {
                header
                Rectangle().fill(Deck.line).frame(height: 1).padding(.top, 14)
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.top, 22)
                footer
            }
            .padding(.horizontal, 30)
            .padding(.top, 34)
            .padding(.bottom, 24)
            Scanlines()
        }
        .foregroundColor(Deck.text)
        .font(Deck.mono(12))
        .frame(width: 640, height: 460)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            HStack(spacing: 8) {
                Rectangle().fill(Deck.magenta).frame(width: 3, height: 14).shadow(color: Deck.magenta, radius: 4)
                Text("CYBERDECK").font(Deck.mono(14, .bold)).tracking(3).foregroundColor(Deck.bright)
                Text("// \(model.step.title)").font(Deck.mono(11)).tracking(2).foregroundColor(Deck.dim)
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(Array(model.steps.enumerated()), id: \.element) { i, s in
                    let here = model.steps.firstIndex(of: model.step) ?? 0
                    Capsule()
                        .fill(i == here ? Deck.cyan : i < here ? Deck.magenta.opacity(0.7) : Deck.dim.opacity(0.3))
                        .frame(width: i == here ? 26 : 14, height: 3)
                        .shadow(color: i == here ? Deck.cyan : .clear, radius: 4)
                }
                Text(String(format: "%02d/%02d", (model.steps.firstIndex(of: model.step) ?? 0) + 1, model.steps.count))
                    .font(Deck.mono(10)).foregroundColor(Deck.dim).padding(.leading, 6)
            }
            .animation(.easeOut(duration: 0.25), value: model.step)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .welcome: WelcomeStep()
        case .tools: ToolsStep(model: model)
        case .personal: PersonalStep(model: model)
        case .permission: PermissionStep(model: model)
        case .done: DoneStep(model: model)
        }
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 12) {
            if model.step != .welcome && model.step != .done && model.step != .permission {
                Button("BACK") { model.back() }.buttonStyle(GhostButton()).disabled(model.installing)
            }
            footnote
            Spacer()
            switch model.step {
            case .welcome:
                Button("BEGIN") { model.next() }.buttonStyle(PrimaryButton()).keyboardShortcut(.defaultAction)
            case .tools:
                Button(model.missing.isEmpty ? "CONTINUE" : "CONTINUE ANYWAY") { model.next() }
                    .buttonStyle(model.missing.isEmpty ? AnyButtonStyle(PrimaryButton()) : AnyButtonStyle(GhostButton(color: Deck.cyan)))
                    .keyboardShortcut(.defaultAction)
            case .personal:
                Button(model.installing ? "INSTALLING…" : "INSTALL") { model.next() }
                    .buttonStyle(PrimaryButton()).disabled(model.installing).keyboardShortcut(.defaultAction)
            case .permission:
                Button(model.accessGranted ? "CONTINUE" : "SKIP FOR NOW") { model.next() }
                    .buttonStyle(model.accessGranted ? AnyButtonStyle(PrimaryButton()) : AnyButtonStyle(GhostButton()))
            case .done:
                Button("CLOSE") { NSApp.terminate(nil) }.buttonStyle(GhostButton())
                Button("LAUNCH CYBERDECK") { model.launch() }
                    .buttonStyle(PrimaryButton(color: Deck.magenta)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(.top, 16)
    }

    @ViewBuilder private var footnote: some View {
        if model.step == .tools && !model.missing.isEmpty {
            Text("without them: " + model.missing.map(\.breaks).joined(separator: ", "))
                .font(Deck.mono(10)).foregroundColor(Deck.magenta.opacity(0.85)).lineLimit(2)
        } else if model.step == .personal, let err = model.installError {
            Text("install failed: \(err)").font(Deck.mono(10)).foregroundColor(Deck.magenta).lineLimit(2)
        } else if model.step == .personal && model.installing {
            ProgressView().controlSize(.small).tint(Deck.cyan)
        }
    }
}

/// Lets the footer swap button styles by state.
struct AnyButtonStyle: ButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: ButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

// MARK: - steps

struct StepTitle: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Deck.mono(20, .bold)).foregroundColor(Deck.bright)
            Text(subtitle).font(Deck.mono(12)).foregroundColor(Deck.dim).fixedSize(horizontal: false, vertical: true)
                .lineSpacing(3)
        }
    }
}

struct WelcomeStep: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            StepTitle(title: "Jack in.",
                      subtitle: "CYBERDECK turns every login into a neon command centre: a live dashboard on the left, a terminal grid on the right.")
            LayoutPreview().frame(height: 120)
            VStack(alignment: .leading, spacing: 6) {
                bullet("installs into ~/.cyberdeck · plus 3 login items and a ~/.zshrc block")
                bullet("runs at login, or any time with `deck boot`")
                bullet("everything stays on this Mac · 127.0.0.1 only")
            }
        }
    }

    private func bullet(_ s: String) -> some View {
        HStack(spacing: 8) {
            Text("›").foregroundColor(Deck.cyan)
            Text(s).foregroundColor(Deck.text.opacity(0.85))
        }.font(Deck.mono(11))
    }
}

/// A miniature of the screen layout: dashboard left, the four terminal panes right.
struct LayoutPreview: View {
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height, gap: CGFloat = 4
            let dashW = w * 0.48
            HStack(spacing: gap) {
                pane("DASHBOARD", Deck.cyan, big: true).frame(width: dashW)
                VStack(spacing: gap) {
                    HStack(spacing: gap) {
                        pane("btop", Deck.magenta)
                        VStack(spacing: gap) { pane("matrix", Deck.green); pane("netwatch", Deck.magenta) }
                            .frame(width: (w - dashW) * 0.36)
                    }
                    .frame(height: h * 0.52)
                    pane("console", Deck.cyan)
                }
            }
        }
        .padding(6)
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Deck.line, lineWidth: 1))
    }

    private func pane(_ label: String, _ color: Color, big: Bool = false) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 2).fill(color.opacity(big ? 0.10 : 0.06))
            RoundedRectangle(cornerRadius: 2).stroke(color.opacity(0.55), lineWidth: 1)
            Text(label.uppercased()).font(Deck.mono(big ? 10 : 8, .bold)).tracking(1.5)
                .foregroundColor(color).padding(6)
        }
    }
}

struct ToolsStep: View {
    @ObservedObject var model: WizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                StepTitle(title: "Tools", subtitle: "The panes run on a few small Homebrew tools.")
                Spacer()
                HStack(spacing: 6) { Pulse(); Text("LIVE").font(Deck.mono(9)).tracking(2).foregroundColor(Deck.dim) }
                    .padding(.top, 6)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible())], alignment: .leading, spacing: 9) {
                ForEach(model.tools) { t in
                    HStack(spacing: 10) {
                        Text(t.installed ? "✓" : "✕").font(Deck.mono(12, .bold))
                            .foregroundColor(t.installed ? Deck.green : Deck.magenta).frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(t.name).foregroundColor(t.installed ? Deck.text : Deck.bright).lineLimit(1)
                            Text(t.role).font(Deck.mono(9)).foregroundColor(Deck.dim).lineLimit(1)
                        }
                    }
                }
            }
            if model.missing.isEmpty {
                HStack(spacing: 8) {
                    Text("●").foregroundColor(Deck.green)
                    Text("ALL SYSTEMS NOMINAL").tracking(2).foregroundColor(Deck.green)
                }.font(Deck.mono(11)).padding(.top, 4)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Button("INSTALL MISSING") { model.installTools() }.buttonStyle(PrimaryButton())
                        Text("opens Terminal with:").font(Deck.mono(10)).foregroundColor(Deck.dim)
                    }
                    Text(Tools.commands(for: model.tools).joined(separator: "\n"))
                        .font(Deck.mono(10)).foregroundColor(Deck.cyan.opacity(0.9))
                        .textSelection(.enabled).lineLimit(4)
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Deck.panel)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Deck.line, lineWidth: 1))
                }
            }
        }
    }
}

struct PersonalStep: View {
    @ObservedObject var model: WizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepTitle(title: "Personalise", subtitle: "Optional. Pick one person for the photo + unread-messages widget.")
            VStack(alignment: .leading, spacing: 6) {
                Text("CONTACT FIRST NAME").font(Deck.mono(10)).tracking(2).foregroundColor(Deck.dim)
                TextField("", text: $model.name, prompt: Text("e.g. Alex").foregroundColor(Deck.dim.opacity(0.6)))
                    .textFieldStyle(.plain)
                    .font(Deck.mono(14))
                    .foregroundColor(Deck.bright)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(Deck.panel)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(model.friend.isEmpty ? Deck.line : Deck.cyan.opacity(0.7), lineWidth: 1))
                    .frame(maxWidth: 320)
                Text(model.friend.isEmpty
                     ? "As it appears in Contacts and Photos › People. Leave blank to skip the widget."
                     : "As it appears in Contacts and Photos › People.")
                    .font(Deck.mono(10)).foregroundColor(Deck.dim)
            }
            VStack(alignment: .leading, spacing: 12) {
                toggle("Voice greeting", "a short spoken welcome at boot", $model.voice)
                toggle("Start at login", "run the full sequence when you log in", $model.autoboot)
            }
            .padding(.top, 4)
        }
    }

    private func toggle(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundColor(Deck.bright)
                Text(detail).font(Deck.mono(10)).foregroundColor(Deck.dim)
            }
            Spacer(minLength: 16)
            Toggle("", isOn: value).labelsHidden().toggleStyle(.switch).tint(Deck.cyan)
        }
        .frame(width: 320)
    }
}

struct PermissionStep: View {
    @ObservedObject var model: WizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepTitle(title: "One permission",
                      subtitle: "To show \(model.friend)'s unread messages and photos, the tiny CyberDeck Sync helper needs Full Disk Access. Only it gets access, it only reads that one contact, and nothing leaves this Mac.")
            HStack(spacing: 12) {
                Button("GRANT ACCESS") { model.askForAccess() }.buttonStyle(PrimaryButton())
                Button("OPEN SETTINGS MANUALLY") { model.openSettingsManually() }.buttonStyle(GhostButton())
            }
            Text("Drag the CyberDeck Sync icon into the Full Disk Access list and switch it on.")
                .font(Deck.mono(10)).foregroundColor(Deck.dim)
            HStack(spacing: 10) {
                if model.accessGranted {
                    Text("✓").font(Deck.mono(14, .bold)).foregroundColor(Deck.green)
                    Text("ACCESS GRANTED").tracking(2).foregroundColor(Deck.green)
                } else {
                    Pulse(color: Deck.magenta)
                    Text("WAITING FOR ACCESS").tracking(2).foregroundColor(Deck.magenta)
                }
                Text("· \(model.accessDetail)").foregroundColor(Deck.dim)
            }
            .font(Deck.mono(11))
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Deck.panel)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(model.accessGranted ? Deck.green.opacity(0.5) : Deck.line, lineWidth: 1))
        }
    }
}

struct DoneStep: View {
    @ObservedObject var model: WizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            StepTitle(title: "Deck online.",
                      subtitle: model.autoboot
                        ? "It will run every time you log in. Launch it now to see it."
                        : "Login start is off. Launch it now, or any time with `deck boot`.")
            VStack(alignment: .leading, spacing: 7) {
                row("deck help", "every command")
                row("deck boot", "run the sequence again")
                row("deck setup", "come back here (or hold ⌥ while opening CyberDeck)")
                row("deck uninstall", "remove it and restore your old setup")
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Deck.panel)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Deck.line, lineWidth: 1))
            if !model.options.touchesSystem {
                Text("test install in \(model.root.path) · login items and ~/.zshrc untouched")
                    .font(Deck.mono(9)).foregroundColor(Deck.dim)
            }
        }
    }

    private func row(_ cmd: String, _ what: String) -> some View {
        HStack(spacing: 0) {
            Text(cmd).foregroundColor(Deck.cyan).frame(width: 150, alignment: .leading)
            Text(what).foregroundColor(Deck.dim)
        }.font(Deck.mono(11))
    }
}
