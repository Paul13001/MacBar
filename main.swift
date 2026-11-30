// MacBar — l'état de ton Mac en direct sur la Touch Bar (et dans la barre des menus) :
// processeur, mémoire, température, ventilateurs, batterie, réseau et apps les plus gourmandes.
// Tout est lu localement, rien n'est envoyé sur Internet.

import AppKit
import IOKit
import IOKit.ps
import ServiceManagement
import Darwin
import UserNotifications

// MARK: - Thème

enum Theme {
    static let card = NSColor(white: 1, alpha: 0.10)
    static let track = NSColor(white: 1, alpha: 0.16)
    static let dim = NSColor(white: 1, alpha: 0.55)
    static let green = NSColor(srgbRed: 0.36, green: 0.86, blue: 0.52, alpha: 1)
    static let blue = NSColor(srgbRed: 0.35, green: 0.68, blue: 1.0, alpha: 1)
    static let orange = NSColor(srgbRed: 1.0, green: 0.65, blue: 0.25, alpha: 1)
    static let red = NSColor(srgbRed: 0.95, green: 0.38, blue: 0.35, alpha: 1)
    static let purple = NSColor(srgbRed: 0.72, green: 0.55, blue: 1.0, alpha: 1)

    /// Vert → orange → rouge selon un niveau 0…1
    static func level(_ f: Double, warn: Double = 0.6, bad: Double = 0.85) -> NSColor {
        f < warn ? green : (f < bad ? orange : red)
    }
    static func temp(_ c: Double) -> NSColor { c < 70 ? green : (c < 88 ? orange : red) }
}

// MARK: - Formatage

enum Fmt {
    static func num(_ v: Double, _ digits: Int = 1) -> String {
        String(format: "%.\(digits)f", v).replacingOccurrences(of: ".", with: ",")
    }
    static func bytes(_ b: Double) -> String {
        let go = b / 1_073_741_824
        if go >= 1 { return "\(num(go, go >= 10 ? 0 : 1)) Go" }
        return "\(Int(b / 1_048_576)) Mo"
    }
    static func rate(_ b: Double) -> String {
        if b >= 1_048_576 { return "\(num(b / 1_048_576)) Mo/s" }
        if b >= 1024 { return "\(Int(b / 1024)) Ko/s" }
        return "\(Int(b)) o/s"
    }
    static func rpm(_ r: Double) -> String {
        let f = NumberFormatter(); f.numberStyle = .decimal; f.locale = Locale(identifier: "fr_FR")
        return (f.string(from: NSNumber(value: Int(r))) ?? "\(Int(r))") + " tr/min"
    }
    static func minutes(_ m: Int) -> String { m >= 60 ? "\(m / 60) h \(String(format: "%02d", m % 60))" : "\(m) min" }
}

// MARK: - SMC (température et ventilateurs des Mac Intel)

/// Structure d'échange avec le pilote AppleSMC (80 octets, alignée comme en C).
struct SMCParam {
    var key: UInt32 = 0
    var vMajor: UInt8 = 0, vMinor: UInt8 = 0, vBuild: UInt8 = 0, vReserved: UInt8 = 0
    var vRelease: UInt16 = 0
    var pad0: UInt16 = 0
    var plVersion: UInt16 = 0, plLength: UInt16 = 0
    var cpuPLimit: UInt32 = 0, gpuPLimit: UInt32 = 0, memPLimit: UInt32 = 0
    var dataSize: UInt32 = 0, dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0, pad1: UInt8 = 0, pad2: UInt8 = 0, pad3: UInt8 = 0
    var result: UInt8 = 0, status: UInt8 = 0, data8: UInt8 = 0, pad4: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

final class SMC {
    static let shared = SMC()
    private var conn: io_connect_t = 0
    private var infoCache: [UInt32: (size: UInt32, type: UInt32)] = [:]
    var isOpen: Bool { conn != 0 }

    private init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        if IOServiceOpen(service, mach_task_self_, 0, &conn) != kIOReturnSuccess { conn = 0 }
        IOObjectRelease(service)
    }

    static func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
    static func string(_ c: UInt32) -> String {
        String(bytes: [UInt8(c >> 24 & 0xff), UInt8(c >> 16 & 0xff), UInt8(c >> 8 & 0xff), UInt8(c & 0xff)], encoding: .ascii) ?? "?"
    }

    private func call(_ input: inout SMCParam) -> SMCParam? {
        var output = SMCParam()
        var outSize = MemoryLayout<SMCParam>.stride
        let r = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<SMCParam>.stride, &output, &outSize)
        return r == kIOReturnSuccess && output.result == 0 ? output : nil
    }

    /// Nombre total de clés SMC (pour lister tous les capteurs).
    func keyCount() -> Int { Int(read("#KEY") ?? 0) }
    /// Nom de la clé SMC n° i.
    func key(at i: Int) -> String? {
        guard isOpen else { return nil }
        var p = SMCParam(); p.data8 = 8; p.data32 = UInt32(i)
        guard let o = call(&p) else { return nil }
        return Self.string(o.key)
    }
    /// Type de donnée d'une clé (« sp78 », « flt »…).
    func type(of key: String) -> String? {
        var p = SMCParam(); p.key = Self.code(key); p.data8 = 9
        guard let o = call(&p), o.dataSize > 0 else { return nil }
        return Self.string(o.dataType)
    }

    /// Lit une clé SMC et la convertit en nombre (sp78, fpe2, flt, ui8/16/32).
    func read(_ key: String) -> Double? {
        guard isOpen else { return nil }
        let k = Self.code(key)
        var info = infoCache[k]
        if info == nil {
            var p = SMCParam(); p.key = k; p.data8 = 9
            guard let o = call(&p), o.dataSize > 0 else { return nil }
            info = (o.dataSize, o.dataType); infoCache[k] = info
        }
        var p = SMCParam(); p.key = k; p.dataSize = info!.size; p.data8 = 5
        guard let o = call(&p) else { return nil }
        let b = withUnsafeBytes(of: o.bytes) { Array($0.prefix(Int(info!.size))) }
        switch Self.string(info!.type) {
        case "sp78": return b.count >= 2 ? Double(Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))) / 256 : nil
        case "fpe2": return b.count >= 2 ? Double(UInt16(b[0]) << 8 | UInt16(b[1])) / 4 : nil
        case "flt ": return b.count >= 4 ? Double(b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }) : nil
        case "ui8 ": return b.first.map(Double.init)
        case "ui16": return b.count >= 2 ? Double(UInt16(b[0]) << 8 | UInt16(b[1])) : nil
        case "ui32": return b.count >= 4 ? Double(b.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) : nil
        default: return nil
        }
    }
}

// MARK: - Mesures

struct ProcInfo { let pid: Int32; let name: String; let cpu: Double; let mem: Double }

struct Stats {
    var cpu = 0.0                 // 0…1, tous cœurs confondus
    var cpuHistory: [Double] = []
    var memUsed = 0.0, memTotal = 0.0, swap = 0.0
    var cpuTemp: Double?, gpuTemp: Double?
    var fans: [(rpm: Double, max: Double)] = []
    var battery: Int?, charging = false, plugged = false, batteryMinutes: Int?
    var down = 0.0, up = 0.0     // octets/s
    var procs: [ProcInfo] = []
    var diskFree: Double?
    var memRatio: Double { memTotal > 0 ? memUsed / memTotal : 0 }
    var fanRatio: Double? {
        guard let f = fans.first, f.max > 0 else { return nil }
        return f.rpm / f.max
    }
}

final class Monitor {
    private(set) var stats = Stats()
    private var lastTicks: [UInt64]?
    private var lastNet: (down: UInt64, up: UInt64, at: Date)?
    private var cpuKeys: [String]?
    private var gpuKey: String??
    private let procQueue = DispatchQueue(label: "fr.macbar.ps")
    private var procBusy = false
    private var tickCount = 0

    func sample() {
        tickCount += 1
        sampleCPU(); sampleMemory(); sampleTemps(); sampleNetwork()
        if tickCount % 5 == 1 { sampleBattery(); sampleDisk() }
        sampleProcesses()
    }

    private func sampleCPU() {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return }
        var ticks = [UInt64](repeating: 0, count: 4)
        for c in 0..<Int(count) {
            for s in 0..<4 { ticks[s] += UInt64(UInt32(bitPattern: info[c * Int(CPU_STATE_MAX) + s])) }
        }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        if let last = lastTicks {
            let d = zip(ticks, last).map { $0 &- $1 }
            let idle = Double(d[Int(CPU_STATE_IDLE)])
            let total = Double(d.reduce(0, +))
            if total > 0 { stats.cpu = max(0, min(1, 1 - idle / total)) }
            stats.cpuHistory.append(stats.cpu)
            if stats.cpuHistory.count > 40 { stats.cpuHistory.removeFirst() }
        }
        lastTicks = ticks
    }

    private func sampleMemory() {
        var vm = vm_statistics64()
        var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let r = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) }
        }
        guard r == KERN_SUCCESS else { return }
        let page = Double(vm_kernel_page_size)
        // Comme le Moniteur d'activité : mémoire de l'app + câblée + compressée
        let app = Double(vm.internal_page_count) - Double(vm.purgeable_count)
        stats.memUsed = (app + Double(vm.wire_count) + Double(vm.compressor_page_count)) * page
        stats.memTotal = Double(ProcessInfo.processInfo.physicalMemory)
        var sw = xsw_usage(); var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &sw, &size, nil, 0) == 0 { stats.swap = Double(sw.xsu_used) }
    }

    private func sampleTemps() {
        let smc = SMC.shared
        if cpuKeys == nil {
            // Cœurs (TC1C…), sinon die / proximité
            let cores = (1...16).map { "TC\($0)C" }.filter { (smc.read($0) ?? 0) > 1 }
            cpuKeys = !cores.isEmpty ? cores : ["TC0D", "TC0E", "TC0F", "TC0P", "TC0H"].filter { (smc.read($0) ?? 0) > 1 }
            gpuKey = ["TG0D", "TG0P", "TGDD", "TG0H"].first { (smc.read($0) ?? 0) > 1 }
        }
        let vals = (cpuKeys ?? []).compactMap { smc.read($0) }.filter { $0 > 1 && $0 < 130 }
        stats.cpuTemp = vals.max()
        if let g = gpuKey ?? nil { stats.gpuTemp = smc.read(g) } else { stats.gpuTemp = nil }
        let n = Int(smc.read("FNum") ?? 0)
        stats.fans = (0..<min(n, 4)).compactMap { i in
            guard let r = smc.read("F\(i)Ac") else { return nil }
            return (r, smc.read("F\(i)Mx") ?? 0)
        }
    }

    private func sampleNetwork() {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return }
        defer { freeifaddrs(addrs) }
        var down: UInt64 = 0, up: UInt64 = 0
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK), let data = ifa.ifa_data else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            down += UInt64(d.ifi_ibytes); up += UInt64(d.ifi_obytes)
        }
        let now = Date()
        if let l = lastNet {
            let dt = now.timeIntervalSince(l.at)
            if dt > 0 {
                stats.down = Double(down >= l.down ? down - l.down : 0) / dt
                stats.up = Double(up >= l.up ? up - l.up : 0) / dt
            }
        }
        lastNet = (down, up, now)
    }

    private func sampleBattery() {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            if let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 {
                stats.battery = cur * 100 / max
            }
            stats.charging = d[kIOPSIsChargingKey] as? Bool ?? false
            stats.plugged = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            let key = stats.charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
            if let m = d[key] as? Int, m > 0 { stats.batteryMinutes = m } else { stats.batteryMinutes = nil }
        }
    }

    private func sampleDisk() {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let c = v?.volumeAvailableCapacityForImportantUsage { stats.diskFree = Double(c) }
    }

    /// Les processus les plus gourmands, via ps (voit aussi ceux du système).
    private func sampleProcesses() {
        guard !procBusy else { return }
        procBusy = true
        procQueue.async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-Acro", "pid=,pcpu=,rss=,comm="]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            var list: [ProcInfo] = []
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n").prefix(40) {
                    let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
                    guard parts.count == 4, let pid = Int32(parts[0]), let cpu = Double(parts[1].replacingOccurrences(of: ",", with: ".")),
                          let rss = Double(parts[2]) else { continue }
                    list.append(ProcInfo(pid: pid, name: String(parts[3]), cpu: cpu, mem: rss * 1024))
                }
            }
            // Regroupe les sous-processus d'une même app (Chrome Helper…) sous le nom de l'app
            var merged: [String: ProcInfo] = [:]
            // Une seule liste des apps ouvertes (au lieu d'une recherche par processus)
            let apps = Dictionary(NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
            for pr in list {
                let app = apps[pr.pid]
                let name = app?.localizedName ?? Self.friendly(pr.name)
                if let m = merged[name] {
                    merged[name] = ProcInfo(pid: app != nil ? pr.pid : m.pid, name: name, cpu: m.cpu + pr.cpu, mem: m.mem + pr.mem)
                } else {
                    merged[name] = ProcInfo(pid: pr.pid, name: name, cpu: pr.cpu, mem: pr.mem)
                }
            }
            let top = merged.values.sorted { $0.cpu > $1.cpu }.prefix(10)
            DispatchQueue.main.async { self.stats.procs = Array(top); self.procBusy = false }
        }
    }

    /// « Google Chrome Helper (Renderer) » → « Google Chrome »
    static func friendly(_ n: String) -> String {
        var s = n
        for suffix in [" Helper (Renderer)", " Helper (GPU)", " Helper (Plugin)", " Helper"] {
            if let r = s.range(of: suffix) { s = String(s[..<r.lowerBound]) }
        }
        return s
    }
}

// MARK: - Vues de la Touch Bar

class TBView: NSView {
    let width: CGFloat
    init(width: CGFloat) {
        self.width = width
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: width, height: 30) }

    func card(_ r: NSRect? = nil, color: NSColor = Theme.card) {
        color.setFill()
        NSBezierPath(roundedRect: (r ?? bounds).insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7).fill()
    }
    func text(_ s: String, _ p: NSPoint, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .white) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        (s as NSString).draw(at: p, withAttributes: [.font: font, .foregroundColor: color])
    }
    func textWidth(_ s: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        (s as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)]).width
    }
    func rightText(_ s: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight = .semibold, color: NSColor = .white) {
        text(s, NSPoint(x: bounds.maxX - 9 - textWidth(s, size: size, weight: weight), y: y), size: size, weight: weight, color: color)
    }
    func gauge(_ f: Double, color: NSColor, y: CGFloat = 5) {
        let bar = NSRect(x: 9, y: y, width: bounds.width - 18, height: 6)
        Theme.track.setFill(); NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: max(6, bar.width * CGFloat(min(1, f))), height: bar.height),
                     xRadius: 3, yRadius: 3).fill()
    }
    func onTap(_ sel: Selector, target: AnyObject) {
        let g = NSClickGestureRecognizer(target: target, action: sel)
        g.allowedTouchTypes = .direct
        addGestureRecognizer(g)
    }
}

class StatsView: TBView {
    var stats = Stats() { didSet { needsDisplay = true } }
}

/// Processeur : pourcentage + courbe des 40 dernières mesures.
final class CPUView: StatsView {
    override func draw(_ dirtyRect: NSRect) {
        card()
        let c = Theme.level(stats.cpu)
        text("CPU", NSPoint(x: 9, y: 15.5), size: 9, weight: .bold, color: Theme.dim)
        text("\(Int(stats.cpu * 100)) %", NSPoint(x: 9, y: 1.5), size: 13, weight: .bold, color: c)
        let area = NSRect(x: 62, y: 4, width: bounds.width - 71, height: 22)
        let h = stats.cpuHistory
        guard h.count > 1 else { return }
        let step = area.width / 39
        let path = NSBezierPath()
        let x0 = area.maxX - CGFloat(h.count - 1) * step
        path.move(to: NSPoint(x: x0, y: area.minY))
        for (i, v) in h.enumerated() { path.line(to: NSPoint(x: x0 + CGFloat(i) * step, y: area.minY + area.height * CGFloat(v))) }
        path.line(to: NSPoint(x: area.maxX, y: area.minY)); path.close()
        c.withAlphaComponent(0.35).setFill(); path.fill()
        let line = NSBezierPath(); line.lineWidth = 1.5
        for (i, v) in h.enumerated() {
            let p = NSPoint(x: x0 + CGFloat(i) * step, y: area.minY + area.height * CGFloat(v))
            i == 0 ? line.move(to: p) : line.line(to: p)
        }
        c.setStroke(); line.stroke()
    }
}

final class MemoryView: StatsView {
    override func draw(_ dirtyRect: NSRect) {
        card()
        text("MÉMOIRE", NSPoint(x: 9, y: 15.5), size: 9, weight: .bold, color: Theme.dim)
        rightText("\(Fmt.num(stats.memUsed / 1_073_741_824)) / \(Int((stats.memTotal / 1_073_741_824).rounded())) Go", y: 15, size: 10)
        gauge(stats.memRatio, color: Theme.level(stats.memRatio, warn: 0.75, bad: 0.9))
    }
}

final class TempView: StatsView {
    override func draw(_ dirtyRect: NSRect) {
        card()
        guard let t = stats.cpuTemp else {
            text("TEMPÉRATURE", NSPoint(x: 9, y: 15.5), size: 9, weight: .bold, color: Theme.dim)
            text("indisponible", NSPoint(x: 9, y: 1.5), size: 12, weight: .semibold)
            return
        }
        let c = Theme.temp(t)
        text("TEMP · VENTILO", NSPoint(x: 9, y: 15.5), size: 9, weight: .bold, color: Theme.dim)
        text("\(Int(t.rounded()))°", NSPoint(x: 9, y: 1), size: 13, weight: .bold, color: c)
        if let f = stats.fans.first {
            let fc = (stats.fanRatio ?? 0) > 0.7 ? Theme.orange : Theme.dim
            text(f.rpm < 100 ? "à l'arrêt" : Fmt.rpm(f.rpm), NSPoint(x: 48, y: 2.5), size: 11, weight: .semibold, color: fc)
        }
    }
}

final class BatteryView: StatsView {
    override func draw(_ dirtyRect: NSRect) {
        card()
        guard let b = stats.battery else {
            text("BATTERIE", NSPoint(x: 9, y: 15.5), size: 9, weight: .bold, color: Theme.dim)
            text("—", NSPoint(x: 9, y: 1.5), size: 12, weight: .semibold); return
        }
        let c = b <= 15 ? Theme.red : (b <= 30 ? Theme.orange : Theme.green)
        let state = stats.charging ? "⚡︎ CHARGE" : (stats.plugged ? "BRANCHÉ" : "BATTERIE")
        text(state, NSPoint(x: 9, y: 15.5), size: 9, weight: .bold, color: stats.charging ? Theme.green : Theme.dim)
        text("\(b) %", NSPoint(x: 9, y: 1.5), size: 13, weight: .bold, color: c)
        if let m = stats.batteryMinutes {
            rightText(Fmt.minutes(m), y: 3, size: 10, weight: .medium, color: Theme.dim)
        }
    }
}

final class NetworkView: StatsView {
    override func draw(_ dirtyRect: NSRect) {
        card()
        text("↓", NSPoint(x: 9, y: 15), size: 10, weight: .bold, color: Theme.blue)
        text(Fmt.rate(stats.down), NSPoint(x: 21, y: 15), size: 10, weight: .semibold)
        text("↑", NSPoint(x: 9, y: 2), size: 10, weight: .bold, color: Theme.purple)
        text(Fmt.rate(stats.up), NSPoint(x: 21, y: 2), size: 10, weight: .semibold)
    }
}

/// L'app qui consomme le plus en ce moment (toucher → liste complète).
final class TopView: StatsView {
    override func draw(_ dirtyRect: NSRect) {
        card()
        text("LE PLUS GOURMAND ›", NSPoint(x: 9, y: 15.5), size: 9, weight: .bold, color: Theme.dim)
        guard let p = stats.procs.first else { text("…", NSPoint(x: 9, y: 1.5), size: 12, weight: .semibold); return }
        let pct = "\(Int(p.cpu.rounded())) %"
        let pw = textWidth(pct, size: 12, weight: .bold)
        var name = p.name
        while textWidth(name, size: 12, weight: .semibold) > bounds.width - 30 - pw, name.count > 3 { name = String(name.dropLast(2)) + "…" }
        text(name, NSPoint(x: 9, y: 1.5), size: 12, weight: .semibold)
        rightText(pct, y: 1.5, size: 12, weight: .bold, color: Theme.level(p.cpu / 100, warn: 0.3, bad: 0.8))
    }
}

/// Bouton dessiné (couleur fiable sur la Touch Bar, même hors écran).
final class Pill: TBView {
    var title: String { didSet { needsDisplay = true } }
    var color: NSColor { didSet { needsDisplay = true } }
    var action: (() -> Void)?
    init(_ title: String, color: NSColor, width: CGFloat? = nil) {
        self.title = title; self.color = color
        let w = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]).width
        super.init(width: width ?? ceil(w) + 26)
        onTap(#selector(tapped), target: self)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func tapped() { action?() }
    override func draw(_ dirtyRect: NSRect) {
        card(color: color)
        let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white]
        let sz = (title as NSString).size(withAttributes: attr)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: (bounds.height - sz.height) / 2), withAttributes: attr)
    }
}

// MARK: - API privées de la Touch Bar (comme MTMR / Pock)

enum PrivateTouchBar {
    private static let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY)

    static func setControlStripPresence(_ id: NSTouchBarItem.Identifier, _ present: Bool) {
        guard let sym = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") else { return }
        typealias F = @convention(c) (CFString, Bool) -> Void
        unsafeBitCast(sym, to: F.self)(id.rawValue as CFString, present)
    }
    static func showCloseBox(_ show: Bool) {
        guard let sym = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") else { return }
        typealias F = @convention(c) (Bool) -> Void
        unsafeBitCast(sym, to: F.self)(show)
    }
    @discardableResult
    static func callClass(_ cls: AnyClass, _ name: String, _ a: AnyObject?, _ b: AnyObject? = nil, two: Bool = false) -> Bool {
        let sel = NSSelectorFromString(name)
        guard let m = class_getClassMethod(cls, sel) else { return false }
        let imp = method_getImplementation(m)
        if two {
            typealias F = @convention(c) (AnyClass, Selector, AnyObject?, AnyObject?) -> Void
            unsafeBitCast(imp, to: F.self)(cls, sel, a, b)
        } else {
            typealias F = @convention(c) (AnyClass, Selector, AnyObject?) -> Void
            unsafeBitCast(imp, to: F.self)(cls, sel, a)
        }
        return true
    }
    static func minimize(_ bar: NSTouchBar) {
        if !callClass(NSTouchBar.self, "minimizeSystemModalTouchBar:", bar) {
            callClass(NSTouchBar.self, "minimizeSystemModalFunctionBar:", bar)
        }
    }
    static func addSystemTrayItem(_ item: NSTouchBarItem) { callClass(NSTouchBarItem.self, "addSystemTrayItem:", item) }
    static func present(_ bar: NSTouchBar, tray: NSTouchBarItem.Identifier) {
        let id = tray.rawValue as NSString
        let sel = NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
        if let m = class_getClassMethod(NSTouchBar.self, sel) {
            typealias F = @convention(c) (AnyClass, Selector, AnyObject?, Int64, AnyObject?) -> Void
            unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBar.self, sel, bar, 1, id)
            return
        }
        if !callClass(NSTouchBar.self, "presentSystemModalTouchBar:systemTrayItemIdentifier:", bar, id, two: true) {
            callClass(NSTouchBar.self, "presentSystemModalFunctionBar:systemTrayItemIdentifier:", bar, id, two: true)
        }
    }
}

// MARK: - Contrôleur Touch Bar

/// Bouton de la bande de droite qui retient où le doigt a touché (pour le couper en deux).
final class SplitButton: NSButton {
    var lastTouchX: CGFloat?
    override func touchesBegan(with event: NSEvent) {
        if let t = event.touches(matching: .began, in: self).first { lastTouchX = t.location(in: self).x }
        super.touchesBegan(with: event)
    }
    /// Position du toucher en cours, sinon la dernière retenue.
    func touchX() -> CGFloat? {
        if let e = NSApp.currentEvent, let t = e.allTouches().first { return t.location(in: self).x }
        return lastTouchX
    }
}

func macLog(_ s: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacBar.log")
    let line = "\(Date()) \(s)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

final class BarController: NSObject, NSTouchBarDelegate {
    static let tray = NSTouchBarItem.Identifier("fr.macbar.tray")
    static let cpu = NSTouchBarItem.Identifier("fr.macbar.cpu")
    static let mem = NSTouchBarItem.Identifier("fr.macbar.mem")
    static let temp = NSTouchBarItem.Identifier("fr.macbar.temp")
    static let batt = NSTouchBarItem.Identifier("fr.macbar.batt")
    static let net = NSTouchBarItem.Identifier("fr.macbar.net")
    static let top = NSTouchBarItem.Identifier("fr.macbar.top")
    static let back = NSTouchBarItem.Identifier("fr.macbar.back")
    static let procList = NSTouchBarItem.Identifier("fr.macbar.procs")
    static let activity = NSTouchBarItem.Identifier("fr.macbar.activity")
    static let close = NSTouchBarItem.Identifier("fr.macbar.close")
    static let claude = NSTouchBarItem.Identifier("fr.macbar.claude")

    static let homePage: [NSTouchBarItem.Identifier] = [close, cpu, mem, temp, top, net, batt]
    static let procPage: [NSTouchBarItem.Identifier] = [close, back, procList, activity]

    let bar = NSTouchBar()
    private var trayItem: NSCustomTouchBarItem!
    private let trayButton = SplitButton(title: "", target: nil, action: nil)
    private let cpuView = CPUView(width: 170), memView = MemoryView(width: 150), tempView = TempView(width: 150)
    private let battView = BatteryView(width: 110), netView = NetworkView(width: 105), topView = TopView(width: 200)
    private let procStack = NSStackView()
    private let procScroll = NSScrollView()
    private var stats = Stats()
    private var confirmPID: Int32?

    func install() {
        trayButton.target = self
        trayButton.action = #selector(trayTapped)
        trayButton.bezelColor = NSColor(white: 0.22, alpha: 1)
        trayItem = NSCustomTouchBarItem(identifier: Self.tray)
        trayItem.view = trayButton
        topView.onTap(#selector(showProcs), target: self)
        cpuView.onTap(#selector(showProcs), target: self)

        procStack.orientation = .horizontal
        procStack.spacing = 6
        procScroll.documentView = procStack
        procScroll.hasHorizontalScroller = false
        procScroll.drawsBackground = false
        procScroll.translatesAutoresizingMaskIntoConstraints = false
        procScroll.widthAnchor.constraint(equalToConstant: 760).isActive = true
        procScroll.heightAnchor.constraint(equalToConstant: 30).isActive = true

        bar.delegate = self
        bar.defaultItemIdentifiers = Self.homePage
        // ClaudeBar (l'autre app) peut demander d'ouvrir MacBar
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(present),
                                                            name: NSNotification.Name("fr.macbar.present"), object: nil)
        PrivateTouchBar.showCloseBox(true)
        claimStripIfAlone()
    }

    /// MacBar a sa place dans la bande de droite. On la prend au lancement et quand ClaudeBar la rend
    /// (pas en boucle : ClaudeBar l'emprunte le temps d'ouvrir sa barre).
    private var ownsStrip = false
    private var pausedAt: Date?
    private func claimStripIfAlone() {
        if !ownsStrip {
            PrivateTouchBar.addSystemTrayItem(trayItem)
            ownsStrip = true
            let c = DistributedNotificationCenter.default()
            c.addObserver(self, selector: #selector(reclaim), name: NSNotification.Name("fr.macbar.reclaim"), object: nil)
            c.addObserver(self, selector: #selector(pause), name: NSNotification.Name("fr.macbar.pause"), object: nil)
            c.addObserver(self, selector: #selector(claudeStatus(_:)), name: NSNotification.Name("fr.macbar.claude"), object: nil)
            c.addObserver(self, selector: #selector(dismiss), name: NSNotification.Name("fr.macbar.dismiss"), object: nil)
        }
        // ClaudeBar ouverte (elle envoie « pause » chaque seconde) : on lui laisse la bande
        if let p = pausedAt, Date().timeIntervalSince(p) < 3 { return }
        PrivateTouchBar.setControlStripPresence(Self.tray, true)
    }
    @objc private func pause() { pausedAt = Date() }
    @objc private func reclaim() { pausedAt = nil; PrivateTouchBar.setControlStripPresence(Self.tray, true) }

    func update(_ s: Stats) {
        stats = s
        for v in [cpuView, memView, tempView, battView, netView, topView] as [StatsView] { v.stats = s }
        if bar.defaultItemIdentifiers == Self.procPage { rebuildProcs() }
        if claudeSeen != nil && !showsClaude { claudeSeen = nil; claudeState = nil }
        updateTray()
        claimStripIfAlone()
    }

    // État de ClaudeBar (envoyé chaque seconde) : « work », « perm », « done », « idle »
    private var claudeState: String?
    private var claudeSeen: Date?
    @objc private func claudeStatus(_ n: Notification) {
        claudeSeen = Date()
        let st = n.userInfo?["state"] as? String ?? "idle"
        if st != claudeState { claudeState = st; updateTray() }
    }
    private var showsClaude: Bool {
        guard let t = claudeSeen else { return false }
        return Date().timeIntervalSince(t) < 6
    }

    /// Une pastille de la bande de droite (dessinée comme un bouton séparé).
    struct TrayPill { let id: String; let text: String; let color: NSColor; let fill: NSColor; let width: CGFloat; let size: CGFloat }
    private var tray: (pills: [TrayPill], image: NSImage?) = ([], nil)
    static let pillFill = NSColor(white: 0.21, alpha: 1), pillGap: CGFloat = 5

    private func updateTray() {
        var parts: [String] = []
        if let t = stats.cpuTemp { parts.append("\(Int(t.rounded()))°") }
        parts.append("\(Int(stats.cpu * 100)) %")
        let hot = (stats.cpuTemp ?? 0) >= 88 || stats.cpu >= 0.9
        var pills: [TrayPill] = []
        if showsClaude { pills.append(TrayPill(id: "claude", text: "✳︎", color: claudeColor, fill: Self.pillFill, width: 32, size: 17)) }
        if !pills.isEmpty {
            // Boutons dessinés côte à côte : ✳︎ (ClaudeBar), température (MacBar)
            pills.append(TrayPill(id: "mac", text: parts[0], color: .white,
                                  fill: hot ? Theme.red.withAlphaComponent(0.7) : Self.pillFill, width: 42, size: 13))
            trayButton.isBordered = false   // pas de cadre commun : des boutons séparés
            trayButton.attributedTitle = NSAttributedString(string: "")
            trayButton.imagePosition = .imageOnly
            let img = Self.pillsImage(pills)
            tray = (pills, img)
            trayButton.image = img
        } else {
            tray = ([], nil)
            trayButton.image = nil
            trayButton.isBordered = true
            trayButton.imagePosition = .noImage
            trayButton.bezelColor = hot ? Theme.red.withAlphaComponent(0.6) : NSColor(white: 0.22, alpha: 1)
            trayButton.attributedTitle = NSAttributedString(string: parts.joined(separator: " · "), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
        }
    }
    private var claudeColor: NSColor {
        switch claudeState {
        case "perm": return .systemYellow
        case "done": return Theme.green
        default: return NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)
        }
    }

    static func pillsImage(_ pills: [TrayPill]) -> NSImage {
        let h: CGFloat = 30
        let w = pills.reduce(0) { $0 + $1.width } + pillGap * CGFloat(pills.count - 1)
        return NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
            var x: CGFloat = 0
            for p in pills {
                let r = NSRect(x: x, y: 0, width: p.width, height: h)
                p.fill.setFill(); NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
                let a: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: p.size, weight: .bold),
                                                        .foregroundColor: p.color]
                let ts = (p.text as NSString).size(withAttributes: a)
                (p.text as NSString).draw(at: NSPoint(x: r.midX - ts.width / 2, y: r.midY - ts.height / 2), withAttributes: a)
                x += p.width + pillGap
            }
            return true
        }
    }

    /// Un seul bouton (seul moyen pour que les touchers passent) : on regarde quelle pastille a été touchée.
    @objc private func trayTapped() {
        guard let img = tray.image, !tray.pills.isEmpty else { present(); return }
        let w = trayButton.bounds.width
        guard let tx = trayButton.touchX() else { present(); return }
        // L'image est centrée dans le bouton (et parfois réduite)
        let scale = min(1, w / img.size.width)
        let x = (tx - (w - img.size.width * scale) / 2) / scale
        var edge: CGFloat = 0, hit = tray.pills.last!.id
        for p in tray.pills {
            edge += p.width + Self.pillGap / 2
            if x < edge { hit = p.id; break }
            edge += Self.pillGap / 2
        }
        macLog("tap x=\(Int(tx)) → \(hit)")
        switch hit {
        case "claude": post("fr.claudebar.present")
        default: present()
        }
    }
    private func post(_ name: String) {
        DistributedNotificationCenter.default().postNotificationName(NSNotification.Name(name), object: nil,
                                                                     userInfo: nil, deliverImmediately: true)
    }

    private func rebuildProcs() {
        procStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for p in stats.procs.prefix(8) {
            let app = NSRunningApplication(processIdentifier: p.pid)
            let confirming = confirmPID == p.pid
            let label = confirming ? "✕ Quitter \(p.name) ?" : "\(p.name) · \(Int(p.cpu.rounded())) % · \(Fmt.bytes(p.mem))"
            let color = confirming ? Theme.red.withAlphaComponent(0.85)
                : Theme.level(p.cpu / 100, warn: 0.3, bad: 0.8).withAlphaComponent(p.cpu >= 30 ? 0.55 : 0.0).blended(withFraction: p.cpu >= 30 ? 0 : 1, of: NSColor(white: 0.25, alpha: 1))!
            let pill = Pill(label, color: color)
            if app != nil && app?.bundleIdentifier != Bundle.main.bundleIdentifier {
                let pid = p.pid
                pill.action = { [weak self] in self?.tapProc(pid) }
            }
            procStack.addArrangedSubview(pill)
        }
        procStack.layoutSubtreeIfNeeded()
        procStack.frame = NSRect(x: 0, y: 0, width: procStack.fittingSize.width, height: 30)
    }

    /// 1er toucher : demande confirmation ; 2e toucher : quitte l'app proprement.
    private func tapProc(_ pid: Int32) {
        if confirmPID == pid {
            NSRunningApplication(processIdentifier: pid)?.terminate()
            confirmPID = nil
        } else {
            confirmPID = pid
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                if self?.confirmPID == pid { self?.confirmPID = nil; self?.rebuildProcs() }
            }
        }
        rebuildProcs()
    }

    @objc func present() { bar.defaultItemIdentifiers = Self.homePage; PrivateTouchBar.present(bar, tray: Self.tray) }
    @objc private func showProcs() { confirmPID = nil; rebuildProcs(); bar.defaultItemIdentifiers = Self.procPage }
    @objc private func showHome() { bar.defaultItemIdentifiers = Self.homePage }
    /// Referme la barre et rend la Touch Bar normale.
    @objc func dismiss() { bar.defaultItemIdentifiers = Self.homePage; PrivateTouchBar.minimize(bar) }
    @objc func openActivityMonitor() {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
                                           configuration: NSWorkspace.OpenConfiguration())
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: id)
        switch id {
        case Self.close:
            let b = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Fermer")!,
                             target: self, action: #selector(dismiss))
            b.bezelColor = NSColor(white: 0.30, alpha: 1)
            b.widthAnchor.constraint(equalToConstant: 44).isActive = true
            item.view = b
        case Self.cpu: item.view = cpuView
        case Self.mem: item.view = memView
        case Self.temp: item.view = tempView
        case Self.top: item.view = topView
        case Self.net: item.view = netView; item.visibilityPriority = .low
        case Self.batt: item.view = battView; item.visibilityPriority = .low
        case Self.back:
            item.view = NSButton(image: NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Retour")!,
                                 target: self, action: #selector(showHome))
        case Self.procList: item.view = procScroll
        case Self.activity:
            let b = NSButton(image: NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Moniteur d'activité")!,
                             target: self, action: #selector(openActivityMonitor))
            item.view = b
        default: return nil
        }
        return item
    }
}

// MARK: - Barre des menus

final class MenuController: NSObject, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    weak var bar: BarController?
    private var stats = Stats()

    func install() {
        item.button?.image = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: "MacBar")
        item.button?.imagePosition = .imageLeading
        menu.delegate = self
        item.menu = menu
    }

    func update(_ s: Stats) {
        stats = s
        let title = s.cpuTemp.map { " \(Int($0.rounded()))°" } ?? " \(Int(s.cpu * 100)) %"
        item.button?.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)])
    }

    private func info(_ s: String) -> NSMenuItem {
        let i = NSMenuItem(title: s, action: nil, keyEquivalent: ""); i.isEnabled = false; return i
    }

    var onDashboard: (() -> Void)?
    @objc private func openDashboard() { onDashboard?() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = stats
        let dash = NSMenuItem(title: "Ouvrir le tableau de bord", action: #selector(openDashboard), keyEquivalent: "d")
        dash.target = self
        dash.image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: nil)
        menu.addItem(dash)
        menu.addItem(.separator())
        menu.addItem(info("Processeur : \(Int(s.cpu * 100)) %"))
        menu.addItem(info("Mémoire : \(Fmt.bytes(s.memUsed)) / \(Fmt.bytes(s.memTotal))" + (s.swap > 0 ? " · swap \(Fmt.bytes(s.swap))" : "")))
        if let t = s.cpuTemp { menu.addItem(info("Température CPU : \(Int(t.rounded())) °C")) }
        if let g = s.gpuTemp, g > 1 { menu.addItem(info("Température GPU : \(Int(g.rounded())) °C")) }
        for (i, f) in s.fans.enumerated() {
            menu.addItem(info("Ventilateur \(s.fans.count > 1 ? "\(i + 1) " : ""): \(f.rpm < 100 ? "à l'arrêt" : Fmt.rpm(f.rpm))"))
        }
        if let b = s.battery {
            var line = "Batterie : \(b) %"
            if s.charging { line += " · en charge" } else if s.plugged { line += " · branché" }
            if let m = s.batteryMinutes { line += s.charging ? " · pleine dans \(Fmt.minutes(m))" : " · reste \(Fmt.minutes(m))" }
            menu.addItem(info(line))
        }
        menu.addItem(info("Réseau : ↓ \(Fmt.rate(s.down))  ↑ \(Fmt.rate(s.up))"))
        if let d = s.diskFree { menu.addItem(info("Disque : \(Fmt.bytes(d)) libres")) }

        menu.addItem(.separator())
        menu.addItem(info("Les plus gourmands"))
        for p in s.procs.prefix(6) {
            let i = NSMenuItem(title: "\(p.name)  —  \(Int(p.cpu.rounded())) % · \(Fmt.bytes(p.mem))", action: nil, keyEquivalent: "")
            if let app = NSRunningApplication(processIdentifier: p.pid), app.bundleIdentifier != Bundle.main.bundleIdentifier {
                let sub = NSMenu()
                let q = NSMenuItem(title: "Quitter \(p.name)", action: #selector(quitApp(_:)), keyEquivalent: "")
                q.target = self; q.tag = Int(p.pid)
                sub.addItem(q)
                i.submenu = sub
                i.image = app.icon.map { img in let c = img.copy() as! NSImage; c.size = NSSize(width: 16, height: 16); return c }
            } else {
                i.isEnabled = false
            }
            menu.addItem(i)
        }

        menu.addItem(.separator())
        let tb = NSMenuItem(title: "Ouvrir sur la Touch Bar", action: #selector(openBar), keyEquivalent: "t"); tb.target = self
        menu.addItem(tb)
        let ht = NSMenuItem(title: "Tester l'alerte surchauffe", action: #selector(testHeat), keyEquivalent: ""); ht.target = self
        menu.addItem(ht)
        let am = NSMenuItem(title: "Moniteur d'activité", action: #selector(openActivity), keyEquivalent: "m"); am.target = self
        menu.addItem(am)
        let login = NSMenuItem(title: "Lancer au démarrage", action: #selector(toggleLogin), keyEquivalent: ""); login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quitter MacBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func quitApp(_ sender: NSMenuItem) { NSRunningApplication(processIdentifier: Int32(sender.tag))?.terminate() }
    @objc private func openBar() { bar?.present() }
    var onTestHeat: (() -> Void)?
    @objc private func testHeat() { onTestHeat?() }
    @objc private func openActivity() { bar?.openActivityMonitor() }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSSound.beep() }
    }
}

// MARK: - Alerte surchauffe

/// Prévient si le processeur reste au-dessus de 90 °C plus d'une minute (une fois toutes les 10 min au plus).
final class HeatAlert: NSObject, UNUserNotificationCenterDelegate {
    static let limit = 90.0
    private var hotSince: Date?
    private var lastAlert: Date?
    private var asked = false

    func check(_ s: Stats) {
        guard let t = s.cpuTemp, t >= Self.limit else { hotSince = nil; return }
        let now = Date()
        if hotSince == nil { hotSince = now }
        guard now.timeIntervalSince(hotSince!) >= 60 else { return }
        if let l = lastAlert, now.timeIntervalSince(l) < 600 { return }
        lastAlert = now
        notify(temp: t, culprit: s.procs.first)
    }

    func notify(temp: Double, culprit: ProcInfo?) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let c = UNMutableNotificationContent()
            c.title = "🔥 Ton Mac chauffe : \(Int(temp.rounded())) °C"
            if let p = culprit {
                c.body = "Depuis plus d'une minute. Le plus gourmand : \(p.name) (\(Int(p.cpu.rounded())) % du processeur)."
            } else {
                c.body = "Depuis plus d'une minute."
            }
            c.sound = .default
            center.add(UNNotificationRequest(identifier: "heat", content: c, trigger: nil))
        }
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    let monitor = Monitor()
    let bar = BarController()
    let menu = MenuController()
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        bar.install()
        menu.bar = bar
        menu.onTestHeat = { [weak self] in
            guard let self else { return }
            self.heat.notify(temp: self.monitor.stats.cpuTemp ?? 92, culprit: self.monitor.stats.procs.first)
        }
        menu.onDashboard = { [weak self] in self?.dashboard.show() }
        menu.install()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(showDashboard),
                                                            name: NSNotification.Name("fr.macbar.dashboard"), object: nil)
        if CommandLine.arguments.contains("--dashboard") { dashboard.show() }
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("fr.macbar.snapshot"), object: nil, queue: .main) {
            [weak self] n in self?.dashboard.snapshot(to: n.object as? String ?? "/tmp/macbar-dashboard.png")
        }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        timer?.tolerance = 0.3
    }

    func refresh() {
        monitor.sample()
        bar.update(monitor.stats)
        menu.update(monitor.stats)
        heat.check(monitor.stats)
        dashboard.refresh(monitor.stats)
    }
    let heat = HeatAlert()
    let dashboard = DashboardWindow()
    @objc func showDashboard() { dashboard.show(); refresh() }

    /// Double-clic sur l'app alors qu'elle tourne déjà : on ouvre le tableau de bord.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard(); return false
    }
    /// En quittant, les ventilateurs repassent en automatique.
    func applicationWillTerminate(_ n: Notification) {
        if FanControl.manualUsed { FanControl.allAuto() }
    }
}

// MARK: - Modes ligne de commande

func dump() {
    print("SMCParam stride = \(MemoryLayout<SMCParam>.stride) (attendu 80), SMC ouvert : \(SMC.shared.isOpen)")
    let m = Monitor()
    m.sample(); Thread.sleep(forTimeInterval: 1.0); m.sample(); Thread.sleep(forTimeInterval: 1.0)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    let s = m.stats
    print("CPU \(Int(s.cpu * 100)) % · RAM \(Fmt.bytes(s.memUsed))/\(Fmt.bytes(s.memTotal)) · swap \(Fmt.bytes(s.swap))")
    print("Temp CPU \(s.cpuTemp.map { Fmt.num($0) } ?? "—") · GPU \(s.gpuTemp.map { Fmt.num($0) } ?? "—")")
    print("Ventilos \(s.fans.map { "\(Int($0.rpm))/\(Int($0.max))" })")
    print("Batterie \(s.battery ?? -1) % charge=\(s.charging) branché=\(s.plugged) min=\(s.batteryMinutes ?? -1)")
    print("Réseau ↓\(Fmt.rate(s.down)) ↑\(Fmt.rate(s.up)) · disque libre \(s.diskFree.map(Fmt.bytes) ?? "—")")
    for p in s.procs.prefix(6) { print("  \(p.name) \(p.cpu) % \(Fmt.bytes(p.mem))") }
    for k in ["TC0P", "TC0D", "TC0E", "TC0F", "TC1C", "TC2C", "TG0P", "TG0D", "FNum", "F0Ac", "F0Mx", "F1Ac"] {
        print("  \(k) = \(SMC.shared.read(k).map { Fmt.num($0) } ?? "—")")
    }
}

/// Aperçu PNG de la barre (pour vérifier le design sans la Touch Bar).
func renderPreview(to path: String) {
    let m = Monitor()
    for _ in 0..<8 { m.sample(); Thread.sleep(forTimeInterval: 0.4) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    let s = m.stats
    let W: CGFloat = 1004
    let root = NSView(frame: NSRect(x: 0, y: 0, width: W, height: 30))
    root.wantsLayer = true
    root.layer?.backgroundColor = NSColor.black.cgColor
    root.appearance = NSAppearance(named: .darkAqua)
    let close = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)!, target: nil, action: nil)
    close.isBordered = false; close.contentTintColor = .lightGray
    let views: [StatsView] = [CPUView(width: 170), MemoryView(width: 150), TempView(width: 150), TopView(width: 200),
                              NetworkView(width: 105), BatteryView(width: 110)]
    views.forEach { $0.stats = s }
    let stack = NSStackView(views: [close] + views)
    stack.spacing = 8
    stack.frame = NSRect(x: 8, y: 0, width: W - 16, height: 30)
    stack.distribution = .gravityAreas
    root.addSubview(stack)
    root.layoutSubtreeIfNeeded()
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * 2), pixelsHigh: 60, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = root.bounds.size
    root.cacheDisplay(in: root.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    print("Aperçu → \(path)")
}

/// Icône de l'app (thermomètre sur fond sombre).
func renderIcon(to dir: String) {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                       ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let r = NSRect(x: 0, y: 0, width: px, height: px)
        let inset = r.insetBy(dx: CGFloat(px) * 0.1, dy: CGFloat(px) * 0.1)
        NSGradient(starting: NSColor(white: 0.20, alpha: 1), ending: NSColor(white: 0.06, alpha: 1))!
            .draw(in: NSBezierPath(roundedRect: inset, xRadius: CGFloat(px) * 0.18, yRadius: CGFloat(px) * 0.18), angle: -90)
        let cfg = NSImage.SymbolConfiguration(pointSize: CGFloat(px) * 0.45, weight: .semibold)
            .applying(.init(paletteColors: [Theme.red, NSColor(white: 0.9, alpha: 1)]))
        if let sym = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
            let s = sym.size
            sym.draw(in: NSRect(x: (CGFloat(px) - s.width) / 2, y: (CGFloat(px) - s.height) / 2, width: s.width, height: s.height))
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/icon_\(name).png"))
    }
}

let args = CommandLine.arguments
if args.contains("--dump") {
    dump()
} else if let i = args.firstIndex(of: "--preview"), i + 1 < args.count {
    renderPreview(to: args[i + 1])
} else if let i = args.firstIndex(of: "--render-icon"), i + 1 < args.count {
    renderIcon(to: args[i + 1])
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
