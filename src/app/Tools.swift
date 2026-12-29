// The Homebrew tools the deck's panes use, and the Terminal command that installs the missing ones.
import AppKit
import Foundation

struct Tool: Identifiable, Equatable {
    enum Kind: Equatable { case homebrew, formula(String), font }

    let id: String
    let name: String
    let role: String      // what it powers
    let breaks: String    // what won't work without it
    let kind: Kind
    var installed = false
}

enum Tools {
    static let prefixes = ["/opt/homebrew", "/usr/local"]  // Apple Silicon, Intel
    static let fontCask = "font-jetbrains-mono-nerd-font"
    static let brewInstaller =
        #"/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)""#

    static let all: [Tool] = [
        Tool(id: "brew", name: "Homebrew", role: "installs everything below",
             breaks: "nothing can be installed", kind: .homebrew),
        Tool(id: "tmux", name: "tmux", role: "terminal grid", breaks: "the terminal grid", kind: .formula("tmux")),
        Tool(id: "btop", name: "btop", role: "system monitor pane", breaks: "the system pane", kind: .formula("btop")),
        Tool(id: "cmatrix", name: "cmatrix", role: "matrix rain pane", breaks: "the matrix pane", kind: .formula("cmatrix")),
        Tool(id: "fastfetch", name: "fastfetch", role: "rig summary", breaks: "the rig summary", kind: .formula("fastfetch")),
        Tool(id: "figlet", name: "figlet", role: "banner", breaks: "the big banner", kind: .formula("figlet")),
        Tool(id: "lolcat", name: "lolcat", role: "banner colours", breaks: "banner colours", kind: .formula("lolcat")),
        Tool(id: "font", name: "JetBrainsMono Nerd Font", role: "icons + type",
             breaks: "icons (they show as boxes)", kind: .font),
    ]

    static func check() -> [Tool] {
        all.map { tool in
            var t = tool
            t.installed = isInstalled(tool.kind)
            return t
        }
    }

    static func isInstalled(_ kind: Tool.Kind) -> Bool {
        let fm = FileManager.default
        switch kind {
        case .homebrew:
            return prefixes.contains { fm.isExecutableFile(atPath: "\($0)/bin/brew") }
        case .formula(let bin):
            return prefixes.contains { fm.isExecutableFile(atPath: "\($0)/bin/\(bin)") }
        case .font:
            let dirs = [Paths.home.appendingPathComponent("Library/Fonts").path, "/Library/Fonts"]
            for dir in dirs {
                let files = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
                if files.contains(where: { $0.hasPrefix("JetBrainsMonoNerdFont") }) { return true }
            }
            return NSFont(name: "JetBrainsMonoNFM-Regular", size: 12) != nil
        }
    }

    /// The exact shell lines run in Terminal for the missing tools.
    static func commands(for tools: [Tool]) -> [String] {
        let missing = tools.filter { !$0.installed }
        guard !missing.isEmpty else { return [] }
        var lines: [String] = []
        if missing.contains(where: { $0.kind == .homebrew }) {
            lines.append(brewInstaller)
            lines.append(#"eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null || /usr/local/bin/brew shellenv)""#)
        }
        let formulas = missing.compactMap { t -> String? in
            if case .formula(let f) = t.kind { return f }
            return nil
        }
        if !formulas.isEmpty { lines.append("brew install " + formulas.joined(separator: " ")) }
        if missing.contains(where: { $0.kind == .font }) { lines.append("brew install --cask \(fontCask)") }
        return lines
    }

    /// Opens Terminal running the install commands.
    static func openInstaller(_ tools: [Tool]) {
        let lines = commands(for: tools)
        guard !lines.isEmpty else { return }
        var script = """
            #!/bin/zsh
            # CYBERDECK: installing the tools the deck uses
            for p in /usr/local/bin /opt/homebrew/bin; do [[ -d $p ]] && PATH="$p:$PATH"; done; export PATH
            clear
            printf '\\e[95mCYBERDECK\\e[0m // installing tools\\n\\n'

            """
        for line in lines {
            script += "printf '\\e[90m$ %s\\e[0m\\n' \(shellQuote(line))\n\(line) || exit 1\n"
        }
        script += "printf '\\n\\e[96mDone.\\e[0m Switch back to CyberDeck setup (it re-checks on its own).\\n'\n"
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cyberdeck-install-tools.command")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch { return }
        run("/usr/bin/open", ["-a", "Terminal", url.path])
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
}
