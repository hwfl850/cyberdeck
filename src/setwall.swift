import AppKit
// Usage: setwall /path/to/image.png  — applies to every connected screen.
let args = CommandLine.arguments
guard args.count > 1 else { print("usage: setwall <image>"); exit(1) }
let url = URL(fileURLWithPath: args[1])
let opts: [NSWorkspace.DesktopImageOptionKey: Any] = [
    .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
    .allowClipping: true,
]
for screen in NSScreen.screens {
    do { try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: opts) }
    catch { print("failed: \(error)"); exit(2) }
}
print("wallpaper -> \(url.lastPathComponent)")
