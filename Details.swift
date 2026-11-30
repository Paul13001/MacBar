// Mesures détaillées pour le tableau de bord (lues seulement quand la fenêtre est ouverte).

import AppKit
import IOKit
import IOKit.ps
import Darwin

struct Sensor: Identifiable { let id: String; let name: String; let group: String; var value: Double }
struct GPUInfo: Identifiable { let id: String; let name: String; var usage: Double }
struct FanInfo: Identifiable { let id: Int; var rpm: Double; var min: Double; var max: Double; var target: Double; var manual: Bool }

struct BatteryDetails {
    var percent = 0, cycles = 0, designCycles = 1000
    var designCapacity = 0, maxCapacity = 0, currentCapacity = 0   // mAh
    var temperature = 0.0        // °C
    var voltage = 0.0            // V
    var amperage = 0.0           // A (négatif = décharge)
    var charging = false, plugged = false, full = false
    var adapterWatts: Int?
    var adapterName: String?
    var minutesLeft: Int?
    var condition = "—"
    var health: Double { designCapacity > 0 ? Double(maxCapacity) / Double(designCapacity) : 0 }
    var watts: Double { voltage * amperage }
}

struct SystemInfo {
    var model = "Mac", cpuName = "—", cores = 0, threads = 0, memory = 0.0
    var macOS = ProcessInfo.processInfo.operatingSystemVersionString
    var bootTime = Date()
}

struct Details {
    var perCore: [Double] = []
    var load: (Double, Double, Double) = (0, 0, 0)
    var memApp = 0.0, memWired = 0.0, memCompressed = 0.0, memCached = 0.0, memFree = 0.0
    var memPressure = 1                       // 1 normal, 2 tendu, 4 critique
    var sensors: [Sensor] = []
    var gpus: [GPUInfo] = []
    var fans: [FanInfo] = []
    var battery = BatteryDetails()
    var diskRead = 0.0, diskWrite = 0.0, diskTotal = 0.0, diskFree = 0.0
    var netTotalDown = 0.0, netTotalUp = 0.0
    var ip: String?
    var thermal = ProcessInfo.ThermalState.nominal
    var system = SystemInfo()
}

/// Échantillonneur détaillé. Toutes les lectures se font sur le fil principal (le SMC n'aime pas le parallélisme).
final class DetailMonitor {
    private(set) var d = Details()
    private var lastCore: [[UInt64]]?
    private var lastDisk: (r: Double, w: Double, at: Date)?
    private var sensorKeys: [(key: String, name: String, group: String)]?
    private var tick = 0

    init() { d.system = Self.systemInfo() }

    func sample() {
        tick += 1
        sampleCores()
        var l = [Double](repeating: 0, count: 3)
        if getloadavg(&l, 3) == 3 { d.load = (l[0], l[1], l[2]) }
        sampleMemory()
        sampleSensors()
        sampleFans()
        sampleGPU()
        if tick % 2 == 1 { sampleDisk() }
        sampleNetworkTotals()
        if tick % 3 == 1 { sampleBattery() }
        d.thermal = ProcessInfo.processInfo.thermalState
    }

    // MARK: Processeur, cœur par cœur

    private func sampleCores() {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var n: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &n) == KERN_SUCCESS, let info else { return }
        var cores: [[UInt64]] = []
        for c in 0..<Int(count) {
            cores.append((0..<4).map { UInt64(UInt32(bitPattern: info[c * Int(CPU_STATE_MAX) + $0])) })
        }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(Int(n) * MemoryLayout<integer_t>.stride))
        if let last = lastCore, last.count == cores.count {
            d.perCore = zip(cores, last).map { now, before in
                let delta = zip(now, before).map { $0 &- $1 }
                let total = Double(delta.reduce(0, +))
                return total > 0 ? max(0, min(1, 1 - Double(delta[Int(CPU_STATE_IDLE)]) / total)) : 0
            }
        }
        lastCore = cores
    }

    // MARK: Mémoire en détail

    private func sampleMemory() {
        var vm = vm_statistics64()
        var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let r = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) }
        }
        guard r == KERN_SUCCESS else { return }
        let page = Double(vm_kernel_page_size)
        d.memApp = (Double(vm.internal_page_count) - Double(vm.purgeable_count)) * page
        d.memWired = Double(vm.wire_count) * page
        d.memCompressed = Double(vm.compressor_page_count) * page
        d.memCached = (Double(vm.external_page_count) + Double(vm.purgeable_count)) * page
        d.memFree = Double(vm.free_count) * page
        var level: Int32 = 1; var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 { d.memPressure = Int(level) }
    }

    // MARK: Tous les capteurs de température du SMC

    static func sensorName(_ k: String) -> (String, String)? {
        let c = Array(k)
        guard c.count == 4, c[0] == "T" else { return nil }
        if k == "TC0P" { return ("Processeur (proximité)", "Processeur") }
        if k == "TC0D" { return ("Processeur (puce)", "Processeur") }
        if k == "TC0E" { return ("Processeur (puce, moyenne)", "Processeur") }
        if k == "TC0F" { return ("Processeur (puce, pointe)", "Processeur") }
        if k == "TC0H" { return ("Processeur (dissipateur)", "Processeur") }
        if c[1] == "C", c[3] == "C", let n = Int(String(c[2])) { return ("Cœur \(n)", "Processeur") }
        if k.hasPrefix("TG") { return (k == "TG0P" ? "Carte graphique (proximité)" : "Carte graphique", "Carte graphique") }
        if k.hasPrefix("TB") { return ("Batterie \(c[2])", "Batterie") }
        if k.hasPrefix("TH") { return ("SSD \(c[2])", "Stockage") }
        if k.hasPrefix("Ts") { return (c[2] == "0" ? "Repose-poignets" : "Boîtier \(c[2])", "Boîtier") }
        if k.hasPrefix("TW") { return ("Wi-Fi", "Autres") }
        if k.hasPrefix("Tm") { return ("Carte mère \(c[2])", "Autres") }
        if k.hasPrefix("TP") || k.hasPrefix("Tp") { return ("Alimentation \(c[2])", "Autres") }
        if k.hasPrefix("TA") || k.hasPrefix("Ta") { return ("Air \(c[2])", "Autres") }
        if k.hasPrefix("TM") { return ("Mémoire \(c[2])", "Autres") }
        return ("Capteur \(k)", "Autres")
    }

    private func sampleSensors() {
        let smc = SMC.shared
        if sensorKeys == nil {
            var keys: [(String, String, String)] = []
            for i in 0..<smc.keyCount() {
                guard let k = smc.key(at: i), k.hasPrefix("T"), let t = smc.type(of: k), t == "sp78" || t == "flt " else { continue }
                guard let v = smc.read(k), v > 5, v < 130, let (name, group) = Self.sensorName(k) else { continue }
                keys.append((k, name, group))
            }
            sensorKeys = keys
        }
        d.sensors = (sensorKeys ?? []).compactMap { s in
            guard let v = smc.read(s.key), v > 5, v < 130 else { return nil }
            return Sensor(id: s.key, name: s.name, group: s.group, value: v)
        }
    }

    private func sampleFans() {
        let smc = SMC.shared
        let n = Int(smc.read("FNum") ?? 0)
        d.fans = (0..<min(n, 4)).map { i in
            FanInfo(id: i, rpm: smc.read("F\(i)Ac") ?? 0, min: smc.read("F\(i)Mn") ?? 0, max: smc.read("F\(i)Mx") ?? 0,
                    target: smc.read("F\(i)Tg") ?? 0, manual: (smc.read("F\(i)Md") ?? 0) >= 1)
        }
    }

    // MARK: Cartes graphiques

    private func sampleGPU() {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(it) }
        var list: [GPUInfo] = []
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any] else { continue }
            let perf = dict["PerformanceStatistics"] as? [String: Any]
            let usage = (perf?["Device Utilization %"] as? Int) ?? (perf?["GPU Activity(%)"] as? Int) ?? 0
            var name = dict["IOClass"] as? String ?? "GPU"
            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(s, kIOServicePlane, &parent) == KERN_SUCCESS {
                if let m = IORegistryEntryCreateCFProperty(parent, "model" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
                    if let data = m as? Data { name = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .controlCharacters) }
                    else if let str = m as? String { name = str }
                }
                IOObjectRelease(parent)
            }
            list.append(GPUInfo(id: "\(list.count)", name: name, usage: Double(usage) / 100))
        }
        d.gpus = list
    }

    // MARK: Disque

    private func sampleDisk() {
        var it: io_iterator_t = 0
        var r = 0.0, w = 0.0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) == KERN_SUCCESS {
            while case let s = IOIteratorNext(it), s != 0 {
                if let st = IORegistryEntryCreateCFProperty(s, "Statistics" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any] {
                    r += (st["Bytes (Read)"] as? Double) ?? Double(st["Bytes (Read)"] as? Int ?? 0)
                    w += (st["Bytes (Write)"] as? Double) ?? Double(st["Bytes (Write)"] as? Int ?? 0)
                }
                IOObjectRelease(s)
            }
            IOObjectRelease(it)
        }
        let now = Date()
        if let l = lastDisk {
            let dt = now.timeIntervalSince(l.at)
            if dt > 0 { d.diskRead = max(0, r - l.r) / dt; d.diskWrite = max(0, w - l.w) / dt }
        }
        lastDisk = (r, w, now)
        if let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey,
                                                                          .volumeAvailableCapacityForImportantUsageKey]) {
            d.diskTotal = Double(v.volumeTotalCapacity ?? 0)
            d.diskFree = Double(v.volumeAvailableCapacityForImportantUsage ?? 0)
        }
    }

    // MARK: Réseau (totaux depuis le démarrage, adresse IP)

    private func sampleNetworkTotals() {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return }
        defer { freeifaddrs(addrs) }
        var down = 0.0, up = 0.0
        var ip: String?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en"), let addr = ifa.ifa_addr else { continue }
            if addr.pointee.sa_family == UInt8(AF_LINK), let data = ifa.ifa_data {
                let x = data.assumingMemoryBound(to: if_data.self).pointee
                down += Double(x.ifi_ibytes); up += Double(x.ifi_obytes)
            } else if addr.pointee.sa_family == UInt8(AF_INET), ip == nil {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    ip = String(cString: host)
                }
            }
        }
        d.netTotalDown = down; d.netTotalUp = up; d.ip = ip
    }

    // MARK: Batterie en détail

    private func sampleBattery() {
        var b = BatteryDetails()
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if s != 0 {
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let p = props?.takeRetainedValue() as? [String: Any] {
                func int(_ k: String) -> Int? { (p[k] as? Int) ?? (p[k] as? NSNumber)?.intValue }
                b.cycles = int("CycleCount") ?? 0
                b.designCycles = int("DesignCycleCount9C") ?? 1000
                b.designCapacity = int("DesignCapacity") ?? 0
                b.maxCapacity = int("AppleRawMaxCapacity") ?? int("NominalChargeCapacity") ?? int("MaxCapacity") ?? 0
                b.currentCapacity = int("AppleRawCurrentCapacity") ?? int("CurrentCapacity") ?? 0
                b.temperature = Double(int("Temperature") ?? 0) / 100
                b.voltage = Double(int("Voltage") ?? 0) / 1000
                let amp = (p["InstantAmperage"] as? NSNumber ?? p["Amperage"] as? NSNumber)?.int64Value ?? 0
                b.amperage = Double(amp > Int64(Int32.max) ? Int64(Int32(truncatingIfNeeded: amp)) : amp) / 1000
                b.charging = p["IsCharging"] as? Bool ?? false
                b.plugged = p["ExternalConnected"] as? Bool ?? false
                b.full = p["FullyCharged"] as? Bool ?? false
                if let a = p["AdapterDetails"] as? [String: Any] {
                    b.adapterWatts = (a["Watts"] as? Int) ?? (a["Watts"] as? NSNumber)?.intValue
                    b.adapterName = a["Name"] as? String
                }
            }
            IOObjectRelease(s)
        }
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                guard let x = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                      (x[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
                if let cur = x[kIOPSCurrentCapacityKey] as? Int, let mx = x[kIOPSMaxCapacityKey] as? Int, mx > 0 { b.percent = cur * 100 / mx }
                let key = b.charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
                if let m = x[key] as? Int, m > 0 { b.minutesLeft = m }
                switch x[kIOPSBatteryHealthKey] as? String {
                case "Good": b.condition = "Bonne"
                case "Fair": b.condition = "Correcte"
                case "Poor": b.condition = "À remplacer"
                case let other?: b.condition = other
                default: b.condition = b.health >= 0.8 ? "Bonne" : "Usée"
                }
            }
        }
        d.battery = b
    }

    // MARK: Infos système

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    static func systemInfo() -> SystemInfo {
        var s = SystemInfo()
        s.model = sysctlString("hw.model") ?? "Mac"
        s.cpuName = (sysctlString("machdep.cpu.brand_string") ?? "—")
            .replacingOccurrences(of: "(R)", with: "").replacingOccurrences(of: "(TM)", with: "")
            .replacingOccurrences(of: "  ", with: " ")
        s.cores = ProcessInfo.processInfo.processorCount
        var phys: Int32 = 0; var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.physicalcpu", &phys, &size, nil, 0) == 0 { s.cores = Int(phys) }
        s.threads = ProcessInfo.processInfo.processorCount
        s.memory = Double(ProcessInfo.processInfo.physicalMemory)
        var tv = timeval(); size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 { s.bootTime = Date(timeIntervalSince1970: TimeInterval(tv.tv_sec)) }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        s.macOS = "macOS \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
        return s
    }
}

// MARK: - Pilotage des ventilateurs (via un petit outil administrateur)

/// Les ventilateurs ne se pilotent qu'en administrateur. On installe une seule fois un petit outil
/// (`smc-helper`, mot de passe demandé par macOS) qui n'accepte que deux ordres : « auto » ou une vitesse entre le min et le max.
enum FanControl {
    static let helperPath = "/Library/Application Support/MacBar/smc-helper"
    static var manualUsed = false

    static var isInstalled: Bool {
        guard let a = try? FileManager.default.attributesOfItem(atPath: helperPath) else { return false }
        let perms = (a[.posixPermissions] as? NSNumber)?.intValue ?? 0
        return (a[.ownerAccountID] as? NSNumber)?.intValue == 0 && perms & 0o4000 != 0
    }

    /// Installe l'outil (macOS affiche sa fenêtre de mot de passe).
    static func install(_ done: @escaping (Bool) -> Void) {
        guard let src = Bundle.main.path(forResource: "smc-helper", ofType: nil) else { done(false); return }
        let q: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let dir = (helperPath as NSString).deletingLastPathComponent
        let cmd = "mkdir -p \(q(dir)) && cp \(q(src)) \(q(helperPath)) && chown root:wheel \(q(helperPath)) && chmod 4755 \(q(helperPath))"
        let script = "do shell script \"\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        DispatchQueue.global().async {
            var err: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&err)
            DispatchQueue.main.async { done(err == nil && isInstalled) }
        }
    }

    @discardableResult
    static func run(_ args: [String]) -> Bool {
        guard isInstalled else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: helperPath)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    static func setRPM(fan: Int, rpm: Double) { manualUsed = true; run(["fan", "\(fan)", "\(Int(rpm))"]) }
    static func auto(fan: Int) { run(["fan", "\(fan)", "auto"]) }
    static func allAuto() { run(["auto"]) }
}
