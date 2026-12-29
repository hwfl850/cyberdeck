// deckd — native CYBERDECK local stats server (Swift port of deck_server.py).
//
// Serves the dashboard (~/.cyberdeck/web), cached friend data and photos
// (~/.cyberdeck/cache), and live telemetry as JSON on 127.0.0.1 only.
//
// Design:
//   * One BSD listening socket watched by a GCD read source. Nothing runs while
//     no requests arrive: no timers, no polling threads. Each accepted client
//     is served on a GCD worker (blocking I/O with 5 s timeouts), one request
//     per connection, then closed. SIGPIPE is ignored and SO_NOSIGPIPE set.
//   * Telemetry comes from native APIs (sysctl, Mach host statistics, statfs,
//     IOKit power sources, routing sysctls, SystemConfiguration, libproc).
//     The only subprocess left is /bin/ps (pid/%cpu/%mem only) for the
//     top-process list: ps is setuid root, and an unprivileged process cannot
//     read the CPU time of other users' processes (WindowServer, daemons) any
//     other way. Names for the 7 rows kept are read natively.
//   * cpu_pct is overall busy % from HOST_CPU_LOAD_INFO tick deltas between
//     samples (the Python version summed per-process %cpu).
//   * Radar keeps the Python 4 s TTL cache; reverse-DNS names are cached
//     forever per IP and resolved off the request path with a short wait.
//   * JSON is emitted with Python's json.dumps conventions (key order,
//     ", "/": " separators, ASCII-only escapes, shortest float repr).
//
// Build: swiftc -O deckd.swift -o deckd      Run: deckd [port]   (default 7777)

import Darwin
import Foundation
import IOKit.ps
import SystemConfiguration

// MARK: - Configuration

let home = NSHomeDirectory()
let webRoot = home + "/.cyberdeck/web"
let cacheRoot = home + "/.cyberdeck/cache"
let photoRoot = cacheRoot + "/photos"
let contentTypes = [
    "html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8",
    "css": "text/css; charset=utf-8", "json": "application/json",
    "jpg": "image/jpeg", "png": "image/png",
]
let notFoundBody = "404 // NODE NOT FOUND"
let radarTTL = 4.0
let maxLan = 12
let maxLinks = 8
let sampleInterval = 1.0      // concurrent /api/stats calls inside this window share a sample
let dnsWait = 0.5             // longest a radar refresh waits for new reverse-DNS answers
let ioTimeout = 5             // seconds, per client socket read/write
let maxRequestHead = 65_536  // oversized heads get a 400

// MARK: - JSON (Python json.dumps compatible)

indirect enum JSON {
    case int(Int)
    case double(Double)
    case string(String)
    case bool(Bool)
    case null
    case array([JSON])
    case object([(String, JSON)])

    var encoded: String {
        var out = ""
        write(to: &out)
        return out
    }

    private func write(to out: inout String) {
        switch self {
        case .int(let value): out += String(value)
        case .double(let value): out += value.description
        case .string(let value): JSON.writeString(value, to: &out)
        case .bool(let value): out += value ? "true" : "false"
        case .null: out += "null"
        case .array(let items):
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += ", " }
                item.write(to: &out)
            }
            out += "]"
        case .object(let pairs):
            out += "{"
            for (index, (key, value)) in pairs.enumerated() {
                if index > 0 { out += ", " }
                JSON.writeString(key, to: &out)
                out += ": "
                value.write(to: &out)
            }
            out += "}"
        }
    }

    private static func writeString(_ text: String, to out: inout String) {
        out += "\""
        for unit in text.utf16 {
            switch unit {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x20...0x7E: out.unicodeScalars.append(Unicode.Scalar(UInt8(unit)))
            default: out += String(format: "\\u%04x", unit)
            }
        }
        out += "\""
    }
}

// MARK: - Small helpers

/// Python's round(x, 1): printf rounds the exact binary value, as Python does.
func round1(_ value: Double) -> Double {
    Double(String(format: "%.1f", value)) ?? value
}

/// Python str slicing by code points.
func prefixScalars(_ text: String, _ count: Int) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.prefix(count)))
}

/// Python pathlib's Path(text).name.
func lastPathComponent(_ path: String) -> String {
    let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
    return trimmed.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
}

func now() -> Double { Date().timeIntervalSince1970 }

func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "" }
    return String(cString: buffer)
}

func sysctlValue<T: BitwiseCopyable>(_ name: String, initial: T) -> T? {
    var value = initial
    var size = MemoryLayout<T>.size
    return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
}

/// Reads a routing/interface sysctl table (variable-length message list).
func sysctlTable(_ mib: [Int32]) -> [UInt8] {
    var mib = mib
    var size = 0
    guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return [] }
    return Array(buffer.prefix(size))
}

/// Iterates routing messages: each starts with a UInt16 total length.
func forEachMessage(_ table: [UInt8], _ body: (UnsafeRawPointer, Int) -> Void) {
    table.withUnsafeBytes { raw in
        var offset = 0
        while offset + 4 <= raw.count {
            let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            guard length > 0, offset + length <= raw.count else { return }
            body(raw.baseAddress! + offset, length)
            offset += length
        }
    }
}

func ipv4String(_ addr: in_addr) -> String {
    var addr = addr
    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    return inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)).map { String(cString: $0) } ?? ""
}

func ipv6String(_ addr: in6_addr) -> String {
    var addr = addr
    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    return inet_ntop(AF_INET6, &addr, &buffer, socklen_t(buffer.count)).map { String(cString: $0) } ?? ""
}

/// Runs a program (no shell) and returns its stdout, like subprocess.run(timeout=3).
func runCommand(_ argv: [String], timeout: Double = 3) -> String {
    var pipeFds: [Int32] = [0, 0]
    guard pipe(&pipeFds) == 0 else { return "" }
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
    }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, pipeFds[1], 1)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
    let cArgs = argv.map { strdup($0) } + [nil]
    defer { cArgs.forEach { free($0) } }
    var pid: pid_t = 0
    let status = posix_spawn(&pid, argv[0], &actions, &attributes, cArgs, environ)
    close(pipeFds[1])
    defer { close(pipeFds[0]) }
    guard status == 0 else { return "" }
    let output = readAll(fd: pipeFds[0], deadline: now() + timeout)
    if output == nil { kill(pid, SIGKILL) }
    var exitStatus: Int32 = 0
    while waitpid(pid, &exitStatus, 0) == -1 && errno == EINTR {}
    return output.map { String(decoding: $0, as: UTF8.self) } ?? ""
}

/// Reads a pipe to EOF; nil if the deadline passes first.
func readAll(fd: Int32, deadline: Double) -> [UInt8]? {
    var data = [UInt8]()
    var chunk = [UInt8](repeating: 0, count: 65_536)
    while true {
        let remaining = Int32(max(0, (deadline - now()) * 1000))
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&poller, 1, remaining)
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0 else { return nil }
        let count = read(fd, &chunk, chunk.count)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { return data }
        data += chunk.prefix(count)
    }
}

// MARK: - Static host facts (computed once)

struct HostInfo {
    let host: String
    let user: String
    let cpu: String
    let cores: Int
    let os: String
    let memTotal: Int
    let boot: Int

    static func load() -> HostInfo {
        HostInfo(host: shortHostName(), user: firstName(), cpu: sysctlString("machdep.cpu.brand_string"),
                 cores: ProcessInfo.processInfo.processorCount, os: productVersion(),
                 memTotal: Int(sysctlValue("hw.memsize", initial: UInt64(0)) ?? 0),
                 boot: bootTime())
    }

    var json: [(String, JSON)] {
        [("host", .string(host)), ("user", .string(user)), ("cpu", .string(cpu)), ("cores", .int(cores)),
         ("os", .string(os)), ("mem_total", .int(memTotal)), ("boot", .int(boot))]
    }

    private static func shortHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "" }
        return String(String(cString: buffer).split(separator: ".", omittingEmptySubsequences: false).first ?? "")
    }

    private static func firstName() -> String {
        let fullName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let source = fullName.isEmpty ? (ProcessInfo.processInfo.environment["USER"] ?? "operator") : fullName
        return source.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? source
    }

    /// Same source sw_vers -productVersion reads.
    private static func productVersion() -> String {
        let plist = NSDictionary(contentsOfFile: "/System/Library/CoreServices/SystemVersion.plist")
        if let version = plist?["ProductVersion"] as? String { return version }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
                                  : "\(v.majorVersion).\(v.minorVersion)"
    }

    private static func bootTime() -> Int {
        guard let boot = sysctlValue("kern.boottime", initial: timeval()) else { return Int(now()) }
        return Int(boot.tv_sec)
    }
}

// MARK: - Telemetry sources

let hostPort = mach_host_self()

typealias CPUTicks = (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)

func cpuTicks() -> CPUTicks {
    var info = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return (0, 0, 0, 0) }
    let t = info.cpu_ticks
    return (t.0, t.1, t.2, t.3)   // CPU_STATE_USER, SYSTEM, IDLE, NICE
}

/// Busy share of all cores between two tick samples, 0–100.
func busyPercent(from old: CPUTicks, to new: CPUTicks) -> Double {
    let busy = Double(new.user &- old.user) + Double(new.system &- old.system) + Double(new.nice &- old.nice)
    let total = busy + Double(new.idle &- old.idle)
    return total > 0 ? min(100, 100 * busy / total) : 0
}

func memory(total: Int) -> JSON {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
        }
    }
    let pages = result == KERN_SUCCESS
        ? Int(stats.active_count) + Int(stats.wire_count) + Int(stats.compressor_page_count) : 0
    let used = pages * Int(vm_kernel_page_size)
    let safeTotal = max(total, 1)
    return .object([("used", .int(used)), ("total", .int(safeTotal)),
                    ("pct", .double(round1(Double(100 * used) / Double(safeTotal))))])
}

func disk() -> JSON {
    var fs = statfs()
    guard statfs("/", &fs) == 0 else { return .object([("used", .int(0)), ("total", .int(0)), ("pct", .double(0))]) }
    let total = Int(fs.f_blocks) * Int(fs.f_bsize)
    let used = (Int(fs.f_blocks) - Int(fs.f_bfree)) * Int(fs.f_bsize)
    let pct = total > 0 ? round1(Double(100 * used) / Double(total)) : 0
    return .object([("used", .int(used)), ("total", .int(total)), ("pct", .double(pct))])
}

func battery() -> JSON {
    let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    let onAC = (IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?) == kIOPSACPowerValue
    let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [AnyObject]
    let battery = sources
        .compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
        .first { ($0[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType }
    guard let battery else {
        return .object([("pct", .null), ("charging", .bool(onAC)), ("state", .string(""))])
    }
    let current = battery[kIOPSCurrentCapacityKey] as? Int ?? 0
    let maximum = battery[kIOPSMaxCapacityKey] as? Int ?? 100
    let pct = maximum > 0 ? Int((Double(current) * 100 / Double(maximum)).rounded()) : current
    return .object([("pct", .int(pct)), ("charging", .bool(onAC)), ("state", .string(batteryState(battery, onAC: onAC)))])
}

/// pmset -g batt's state word; "AC attached; not charging" fails the Python regex, hence "".
func batteryState(_ battery: [String: Any], onAC: Bool) -> String {
    func flag(_ key: String) -> Bool { battery[key] as? Bool ?? false }
    if flag(kIOPSIsFinishingChargeKey) { return "finishing charge" }
    if flag(kIOPSIsChargedKey) { return "charged" }
    if flag(kIOPSIsChargingKey) { return "charging" }
    return onAC ? "" : "discharging"
}

/// 64-bit byte counters summed over en* interfaces (netstat -ibn's Link rows).
/// IFMIB is used because NET_RT_IFLIST2 hands unprivileged callers counters
/// truncated to 32 bits.
func ethernetBytes() -> (rx: Int, tx: Int) {
    guard let names = if_nameindex() else { return (0, 0) }
    defer { if_freenameindex(names) }
    var rx = 0, tx = 0
    var seen = Set<String>()
    var cursor = names
    while cursor.pointee.if_index != 0, let cName = cursor.pointee.if_name {
        let name = String(cString: cName)
        if name.hasPrefix("en"), seen.insert(name).inserted, let data = interfaceData(cursor.pointee.if_index) {
            rx += Int(data.ifi_ibytes)
            tx += Int(data.ifi_obytes)
        }
        cursor += 1
    }
    return (rx, tx)
}

func interfaceData(_ index: UInt32) -> if_data64? {
    var mib: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, Int32(index), IFDATA_GENERAL]
    var mibData = ifmibdata()
    var size = MemoryLayout<ifmibdata>.size
    return sysctl(&mib, UInt32(mib.count), &mibData, &size, nil, 0) == 0 ? mibData.ifmd_data : nil
}

func loadAverage() -> JSON {
    var loads = [Double](repeating: 0, count: 3)
    let count = Int(getloadavg(&loads, 3))
    return .array(loads.prefix(max(count, 0)).map { .double($0) })
}

/// Top processes by %cpu. Needs setuid-root /bin/ps to see other users'
/// processes; names are looked up natively for the few rows kept, since
/// asking ps for `comm` doubles its cost.
func topProcesses(limit: Int = 7) -> [JSON] {
    runCommand(["/bin/ps", "-Ao", "pid=,pcpu=,pmem=", "-r"])
        .split(separator: "\n")
        .prefix(limit)
        .compactMap(processRow)
}

func processRow(_ line: Substring) -> JSON? {
    let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
    guard parts.count == 3, let pid = Int(parts[0]), let cpu = Double(parts[1]), let mem = Double(parts[2]) else {
        return nil
    }
    let name = prefixScalars(lastPathComponent(commandPath(pid_t(pid))), 28)
    return .object([("pid", .int(pid)), ("cpu", .double(cpu)), ("mem", .double(mem)), ("name", .string(name))])
}

/// What ps shows as `comm`: argv[0] when readable (own processes), otherwise
/// the executable path, otherwise the kernel's process name.
func commandPath(_ pid: pid_t) -> String {
    if let argv0 = firstArgument(pid), !argv0.isEmpty { return argv0 }
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 { return String(cString: buffer) }
    return processName(pid)
}

/// argv[0] from KERN_PROCARGS2: argc, exec path, NUL padding, then argv.
func firstArgument(_ pid: pid_t) -> String? {
    let table = sysctlTable([CTL_KERN, KERN_PROCARGS2, pid])
    guard table.count > 4 else { return nil }
    let afterArgc = table.dropFirst(4)
    guard let pathEnd = afterArgc.firstIndex(of: 0),
          let argStart = afterArgc[pathEnd...].firstIndex(where: { $0 != 0 }) else { return nil }
    let argEnd = afterArgc[argStart...].firstIndex(of: 0) ?? afterArgc.endIndex
    return String(decoding: afterArgc[argStart..<argEnd], as: UTF8.self)
}

// MARK: - Stats state

/// Rate counters and samples shared by concurrent /api/stats requests.
final class StatsState {
    private let lock = NSLock()
    private var netRx = 0, netTx = 0, netAt = now()
    private var ticks = cpuTicks()
    private var sampledAt = 0.0
    private var cpuPct = 0.0
    private var procs: [JSON] = []

    init() {
        (netRx, netTx) = ethernetBytes()   // prime counters, as Python's main() does
    }

    /// Python semantics: rate since the previous call, 0 until a previous sample exists.
    func network() -> JSON {
        let (rx, tx) = ethernetBytes()
        let at = now()
        lock.lock()
        let dt = max(0.001, at - netAt)
        let down = netRx != 0 ? max(0, Double(rx - netRx) / dt) : 0
        let up = netTx != 0 ? max(0, Double(tx - netTx) / dt) : 0
        (netRx, netTx, netAt) = (rx, tx, at)
        lock.unlock()
        return .object([("down", .double(down)), ("up", .double(up)), ("rx_total", .int(rx)), ("tx_total", .int(tx))])
    }

    /// CPU busy % since the previous sample plus the top-process list.
    func cpuAndProcesses() -> (Double, [JSON]) {
        lock.lock()
        defer { lock.unlock() }
        if now() - sampledAt >= sampleInterval {
            let fresh = cpuTicks()
            cpuPct = round1(busyPercent(from: ticks, to: fresh))
            ticks = fresh
            procs = topProcesses()
            sampledAt = now()
        }
        return (cpuPct, procs)
    }
}

let hostInfo = HostInfo.load()
let statsState = StatsState()

func stats() -> JSON {
    let (cpuPct, procs) = statsState.cpuAndProcesses()
    let at = now()
    return .object(hostInfo.json + [
        ("now", .double(at)),
        ("uptime", .int(Int(at - Double(hostInfo.boot)))),
        ("load", loadAverage()),
        ("cpu_pct", .double(cpuPct)),
        ("mem", memory(total: hostInfo.memTotal)),
        ("disk", disk()),
        ("battery", battery()),
        ("net", statsState.network()),
        ("procs", .array(procs)),
    ])
}

// MARK: - Perimeter radar
// LAN devices from the kernel ARP table plus live TCP connections from this
// Mac's own processes. Everything is read locally.

struct ArpEntry {
    let ip: String
    let address: in_addr
}

/// Default IPv4 gateway and interface (what `route -n get default` reports).
func defaultRoute() -> (gateway: String, iface: String) {
    let key = "State:/Network/Global/IPv4" as CFString
    let state = SCDynamicStoreCopyValue(nil, key) as? [String: Any]
    return (state?["Router"] as? String ?? "", state?["PrimaryInterface"] as? String ?? "en0")
}

/// First IPv4 address of an interface (`ipconfig getifaddr`).
func interfaceAddress(_ iface: String) -> String {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return "" }
    defer { freeifaddrs(list) }
    var cursor = list
    while let entry = cursor?.pointee {
        if String(cString: entry.ifa_name) == iface, let addr = entry.ifa_addr, addr.pointee.sa_family == AF_INET {
            return ipv4String(UnsafeRawPointer(addr).loadUnaligned(as: sockaddr_in.self).sin_addr)
        }
        cursor = entry.ifa_next
    }
    return ""
}

/// Resolved ARP entries on one interface, in kernel order (`arp -an`).
func arpEntries(iface: String) -> [ArpEntry] {
    let index = if_nametoindex(iface)
    var entries = [ArpEntry]()
    let headerSize = MemoryLayout<rt_msghdr>.size
    forEachMessage(sysctlTable([CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO])) { message, length in
        guard length >= headerSize + MemoryLayout<sockaddr_in>.size + 8 else { return }
        let sin = (message + headerSize).loadUnaligned(as: sockaddr_in.self)
        let link = message + headerSize + roundUp4(Int(sin.sin_len))
        guard link + 8 <= message + length else { return }
        let linkIndex = link.loadUnaligned(fromByteOffset: 2, as: UInt16.self)      // sdl_index
        let macLength = Int(link.load(fromByteOffset: 6, as: UInt8.self))            // sdl_alen
        let macStart = link + 8 + Int(link.load(fromByteOffset: 5, as: UInt8.self))  // after sdl_nlen name bytes
        guard UInt32(linkIndex) == index, macLength > 0, macStart + macLength <= message + length else { return }
        let mac = UnsafeRawBufferPointer(start: macStart, count: macLength)
        guard !(macLength == 6 && mac.allSatisfy { $0 == 0xFF }) else { return }
        entries.append(ArpEntry(ip: ipv4String(sin.sin_addr), address: sin.sin_addr))
    }
    return entries
}

func roundUp4(_ length: Int) -> Int { length > 0 ? 1 + ((length - 1) | 3) : 4 }

func isMulticastOrLinkLocal(_ addr: in_addr) -> Bool {
    let host = UInt32(bigEndian: addr.s_addr)
    return host >> 28 == 0xE || host >> 16 == 0xA9FE
}

/// Reverse-DNS names, cached forever per IP; lookups never block a response for long.
final class NameCache {
    private let lock = NSLock()
    private var names = [String: String]()
    private var pending = [String: DispatchGroup]()

    func names(for ips: [String]) -> [String: String] {
        let groups = ips.compactMap(startLookup)
        let deadline = DispatchTime.now() + dnsWait
        for group in groups { _ = group.wait(timeout: deadline) }
        lock.lock()
        defer { lock.unlock() }
        return names
    }

    private func startLookup(_ ip: String) -> DispatchGroup? {
        lock.lock()
        defer { lock.unlock() }
        if names[ip] != nil { return nil }
        if let group = pending[ip] { return group }
        let group = DispatchGroup()
        pending[ip] = group
        DispatchQueue.global(qos: .utility).async(group: group) {
            let name = NameCache.reverseLookup(ip)
            self.lock.lock()
            self.names[ip] = name
            self.pending[ip] = nil
            self.lock.unlock()
        }
        return group
    }

    /// socket.gethostbyaddr(ip)[0].split(".")[0], or "" on failure.
    private static func reverseLookup(_ ip: String) -> String {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return "" }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
            }
        }
        guard result == 0 else { return "" }
        return String(String(cString: host).split(separator: ".", omittingEmptySubsequences: false).first ?? "")
    }
}

let nameCache = NameCache()

struct LanDevice {
    let ip: String
    let label: String

    var json: JSON {
        .object([("key", .string(ip)), ("kind", .string("lan")), ("ip", .string(ip)), ("label", .string(label))])
    }
}

func lanDevices(gateway: String, iface: String, me: String) -> [LanDevice] {
    let entries = arpEntries(iface: iface).filter { $0.ip != me && !isMulticastOrLinkLocal($0.address) }
    let names = nameCache.names(for: entries.map(\.ip).filter { $0 != gateway })
    let devices = entries.map { entry -> LanDevice in
        let name = entry.ip == gateway ? "GATEWAY" : names[entry.ip] ?? ""
        let fallback = "." + (entry.ip.split(separator: ".").last.map(String.init) ?? "")
        return LanDevice(ip: entry.ip, label: prefixScalars((name.isEmpty ? fallback : name).uppercased(), 14))
    }
    func rank(_ device: LanDevice) -> Int {
        (device.label == "GATEWAY" ? 0 : 2) + (device.label.hasPrefix(".") ? 1 : 0)
    }
    let ranked = devices.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
    return ranked.prefix(maxLan).map(\.element)
}

struct TCPLink {
    let proc: String
    let host: String
    let port: String
    let skip: Bool   // loopback or link-local remote
}

/// ESTABLISHED TCP sockets of every process we may inspect, in pid/fd order
/// (`lsof -nP -iTCP -sTCP:ESTABLISHED -Fcn`).
func establishedConnections() -> [TCPLink] {
    allPids().sorted().flatMap { pid -> [TCPLink] in
        let sockets = socketDescriptors(pid)
        guard !sockets.isEmpty else { return [] }
        let name = processName(pid)
        return sockets.compactMap { tcpRemote(pid: pid, fd: $0, proc: name) }
    }
}

func allPids() -> [pid_t] {
    let estimate = proc_listallpids(nil, 0)
    guard estimate > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return Array(pids.prefix(max(0, Int(count))))
}

func socketDescriptors(_ pid: pid_t) -> [Int32] {
    let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard bytes > 0 else { return [] }
    let stride = MemoryLayout<proc_fdinfo>.stride
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
    let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
    guard filled > 0 else { return [] }
    return fds.prefix(Int(filled) / stride).filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }.map(\.proc_fd)
}

/// Command name as lsof prints it (pbi_name, falling back to pbi_comm).
func processName(_ pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
    return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
}

func tcpRemote(pid: pid_t, fd: Int32, proc: String) -> TCPLink? {
    var info = socket_fdinfo()
    let size = Int32(MemoryLayout<socket_fdinfo>.size)
    guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
          info.psi.soi_kind == SOCKINFO_TCP,
          info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_ESTABLISHED else { return nil }
    let inet = info.psi.soi_proto.pri_tcp.tcpsi_ini
    let port = String(UInt16(bigEndian: UInt16(truncatingIfNeeded: inet.insi_fport)))
    if inet.insi_vflag & UInt8(INI_IPV4) != 0 {
        let addr = inet.insi_faddr.ina_46.i46a_addr4
        let host = UInt32(bigEndian: addr.s_addr)
        let skip = host >> 24 == 127 || host >> 16 == 0xA9FE
        return TCPLink(proc: proc, host: ipv4String(addr), port: port, skip: skip)
    }
    guard inet.insi_vflag & UInt8(INI_IPV6) != 0 else { return nil }
    let addr = inet.insi_faddr.ina_6
    let bytes = withUnsafeBytes(of: addr) { Array($0) }
    let loopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
    let linkLocal = bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80
    return TCPLink(proc: proc, host: ipv6String(addr), port: port, skip: loopback || linkLocal)
}

/// Connections to one remote address, with per-process counts in first-seen order.
struct LinkTally {
    let host: String
    let port: String
    var count = 0
    var procs: [(name: String, count: Int)] = []

    mutating func add(_ proc: String) {
        count += 1
        if let slot = procs.firstIndex(where: { $0.name == proc }) {
            procs[slot].count += 1
        } else {
            procs.append((proc, 1))
        }
    }

    var json: JSON {
        let top = procs.reduce(procs[0]) { $1.count > $0.count ? $1 : $0 }.name
        let tail = host.contains(".")
            ? host.split(separator: ".", omittingEmptySubsequences: false).suffix(2).joined(separator: ".")
            : String(host.split(separator: ":", omittingEmptySubsequences: false).last ?? "")
        let word = top.replacingOccurrences(of: "Google Chrome", with: "Chrome")
            .split(separator: " ", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return .object([
            ("key", .string(host)), ("kind", .string("net")), ("ip", .string(host)), ("port", .string(port)),
            ("n", .int(count)), ("proc", .string(top)),
            ("label", .string("\(prefixScalars(word.uppercased(), 8)) \(tail)")),
        ])
    }
}

/// Remote hosts outside the LAN, busiest first (ties keep first-seen order).
func liveLinks(excluding lan: Set<String>) -> [LinkTally] {
    var tallies = [LinkTally]()
    var slots = [String: Int]()
    for link in establishedConnections() where !link.skip && !lan.contains(link.host) {
        let slot = slots[link.host] ?? {
            tallies.append(LinkTally(host: link.host, port: link.port))
            slots[link.host] = tallies.count - 1
            return tallies.count - 1
        }()
        tallies[slot].add(link.proc)
    }
    let ranked = tallies.enumerated().sorted { (-$0.element.count, $0.offset) < (-$1.element.count, $1.offset) }
    return ranked.prefix(maxLinks).map(\.element)
}

/// Radar snapshot, recomputed at most every RADAR_TTL seconds.
final class RadarCache {
    private let lock = NSLock()
    private var computedAt = 0.0
    private var data = JSON.object([])

    func current() -> JSON {
        lock.lock()
        defer { lock.unlock() }
        if now() - computedAt >= radarTTL {
            data = RadarCache.compute()
            computedAt = now()
        }
        return data
    }

    private static func compute() -> JSON {
        let (gateway, iface) = defaultRoute()
        let me = interfaceAddress(iface)
        let lan = lanDevices(gateway: gateway, iface: iface, me: me)
        let links = liveLinks(excluding: Set(lan.map(\.ip)).union([me]))
        return .object([("lan", .array(lan.map(\.json))), ("net", .array(links.map(\.json)))])
    }
}

let radarCache = RadarCache()

// MARK: - HTTP

struct Response {
    let code: Int
    let contentType: String
    let body: [UInt8]

    static func text(_ code: Int, _ body: String) -> Response {
        Response(code: code, contentType: "text/plain", body: Array(body.utf8))
    }

    static func json(_ value: JSON) -> Response {
        Response(code: 200, contentType: "application/json", body: Array(value.encoded.utf8))
    }

    var bytes: [UInt8] {
        let reasons = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 501: "Not Implemented"]
        let head = "HTTP/1.1 \(code) \(reasons[code] ?? "Error")\r\nContent-Type: \(contentType)\r\n"
            + "Cache-Control: no-store\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Array(head.utf8) + body
    }
}

func realPath(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Python pathlib suffix without the dot ("" for dotfiles and trailing dots).
func suffix(of path: String) -> String {
    let name = lastPathComponent(path)
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex else {
        return ""
    }
    return String(name[name.index(after: dot)...])
}

func readFile(_ path: String) -> [UInt8]? {
    let fd = open(path, O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    var data = [UInt8](repeating: 0, count: Int(info.st_size))
    var filled = 0
    while filled < data.count {
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + filled, $0.count - filled) }
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { return nil }
        filled += count
    }
    return data
}

/// Serves base/name only if its fully resolved path (symlinks included) is a
/// regular file strictly inside the resolved base directory.
func serveFile(base: String, name: String) -> Response {
    let joined = name.hasPrefix("/") ? name : base + "/" + name
    guard !name.utf8.contains(0),
          let root = realPath(base), let target = realPath(joined),
          target.hasPrefix(root + "/"), let body = readFile(target) else {
        return .text(404, notFoundBody)
    }
    return Response(code: 200, contentType: contentTypes[suffix(of: target)] ?? "application/octet-stream", body: body)
}

func route(_ target: String) -> Response {
    let path = String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    if path.hasPrefix("/api/stats") { return .json(stats()) }
    if path == "/api/radar" { return .json(radarCache.current()) }
    if path == "/api/friend" { return serveFile(base: cacheRoot, name: "friend.json") }
    if path.hasPrefix("/photos/") { return serveFile(base: photoRoot, name: String(path.dropFirst("/photos/".count))) }
    let name = path == "/" || path.isEmpty ? "index.html" : String(path.drop(while: { $0 == "/" }))
    return serveFile(base: webRoot, name: name)
}

/// Parses the request head and produces the response (Host check first, like Python).
func respond(to head: String, allowedHosts: Set<String>) -> Response {
    let lines = head.components(separatedBy: "\r\n")
    let request = lines[0].split(separator: " ", omittingEmptySubsequences: true)
    guard request.count == 3 else { return .text(400, "400") }
    guard request[0] == "GET" else { return .text(501, "501") }
    let host = lines.dropFirst().lazy
        .compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"),
                  line[..<colon].caseInsensitiveCompare("host") == .orderedSame else { return nil }
            return String(line[line.index(after: colon)...].drop(while: { $0 == " " || $0 == "\t" }))
        }
        .first ?? ""
    guard allowedHosts.contains(host) else { return .text(403, "403") }
    return route(String(request[1]))
}

final class Server {
    private let port: UInt16
    private let allowedHosts: Set<String>
    private var source: DispatchSourceRead?

    init(port: UInt16) {
        self.port = port
        allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
    }

    func start() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 128) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            return false
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "deckd.accept"))
        source.setEventHandler { [unowned self] in self.acceptPending(fd) }
        source.resume()
        self.source = source
        return true
    }

    private func acceptPending(_ listener: Int32) {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            DispatchQueue.global(qos: .utility).async { self.serve(client) }
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        configureClient(fd)
        guard let head = readHead(fd) else { return }
        let response = respond(to: head, allowedHosts: allowedHosts)
        writeAll(fd, response.bytes)
        shutdown(fd, SHUT_WR)
    }

    private func configureClient(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: ioTimeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Reads up to the blank line ending the request head; "" if it is too
    /// large (answered with 400), nil if the client went away or timed out.
    private func readHead(_ fd: Int32) -> String? {
        var data = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let terminator: [UInt8] = [13, 10, 13, 10]
        while data.count < maxRequestHead {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            data += chunk.prefix(count)
            if let end = data.firstRange(of: terminator) {
                return String(decoding: data[..<end.lowerBound], as: UTF8.self)
            }
        }
        return ""
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8]) {
        bytes.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return }
                sent += count
            }
        }
    }
}

// MARK: - Main

func parsePort() -> UInt16 {
    let args = CommandLine.arguments
    guard args.count > 1 else { return 7777 }
    guard let port = UInt16(args[1]), port > 0 else {
        FileHandle.standardError.write("usage: deckd [port]\n".data(using: .utf8)!)
        exit(2)
    }
    return port
}

signal(SIGPIPE, SIG_IGN)
let server = Server(port: parsePort())
guard server.start() else {
    FileHandle.standardError.write("deckd: cannot listen on 127.0.0.1\n".data(using: .utf8)!)
    exit(1)
}
dispatchMain()
