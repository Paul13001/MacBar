// smc-helper — petit outil administrateur de MacBar pour piloter les ventilateurs.
// N'accepte que :
//   smc-helper fan <n> auto        → rend le ventilateur n à macOS
//   smc-helper fan <n> <tr/min>    → vitesse fixe, toujours bornée entre le min et le max du ventilateur
//   smc-helper auto                → tous les ventilateurs en automatique
// Le système de sécurité thermique du Mac reste actif dans tous les cas.

import Foundation
import IOKit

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

var conn: io_connect_t = 0
let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
guard service != 0, IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else {
    FileHandle.standardError.write("SMC inaccessible\n".data(using: .utf8)!); exit(1)
}

func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
func str(_ c: UInt32) -> String {
    String(bytes: [UInt8(c >> 24 & 0xff), UInt8(c >> 16 & 0xff), UInt8(c >> 8 & 0xff), UInt8(c & 0xff)], encoding: .ascii) ?? "?"
}
func call(_ input: inout SMCParam) -> SMCParam? {
    var out = SMCParam(); var size = MemoryLayout<SMCParam>.stride
    let r = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<SMCParam>.stride, &out, &size)
    return r == kIOReturnSuccess && out.result == 0 ? out : nil
}
func info(_ k: String) -> (size: UInt32, type: String)? {
    var p = SMCParam(); p.key = code(k); p.data8 = 9
    guard let o = call(&p), o.dataSize > 0 else { return nil }
    return (o.dataSize, str(o.dataType))
}
func read(_ k: String) -> Double? {
    guard let i = info(k) else { return nil }
    var p = SMCParam(); p.key = code(k); p.dataSize = i.size; p.data8 = 5
    guard let o = call(&p) else { return nil }
    let b = withUnsafeBytes(of: o.bytes) { Array($0.prefix(Int(i.size))) }
    switch i.type {
    case "fpe2": return Double(UInt16(b[0]) << 8 | UInt16(b[1])) / 4
    case "flt ": return Double(b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
    case "ui8 ": return Double(b[0])
    default: return nil
    }
}
@discardableResult
func write(_ k: String, _ v: Double) -> Bool {
    guard let i = info(k) else { return false }
    var data: [UInt8]
    switch i.type {
    case "fpe2": let x = UInt16(max(0, v) * 4); data = [UInt8(x >> 8), UInt8(x & 0xff)]
    case "flt ": data = withUnsafeBytes(of: Float(v)) { Array($0) }
    case "ui8 ": data = [UInt8(max(0, min(255, v)))]
    default: return false
    }
    var p = SMCParam(); p.key = code(k); p.dataSize = i.size; p.dataType = code(i.type); p.data8 = 6
    withUnsafeMutableBytes(of: &p.bytes) { buf in for (j, x) in data.enumerated() where j < buf.count { buf[j] = x } }
    return call(&p) != nil
}

let fanCount = Int(read("FNum") ?? 0)
func setAuto(_ i: Int) { write("F\(i)Md", 0) }
func anyManual() -> Bool { (0..<fanCount).contains { (read("F\($0)Md") ?? 0) >= 1 } }

let a = CommandLine.arguments
if a.count == 2, a[1] == "auto" {
    for i in 0..<fanCount { setAuto(i) }
    write("Ftst", 0)
    exit(0)
}
guard a.count == 4, a[1] == "fan", let i = Int(a[2]), i >= 0, i < fanCount else {
    FileHandle.standardError.write("usage : smc-helper auto | fan <n> auto | fan <n> <tr/min>\n".data(using: .utf8)!); exit(2)
}
if a[3] == "auto" {
    setAuto(i)
    if !anyManual() { write("Ftst", 0) }
    exit(0)
}
guard let wanted = Double(a[3]) else { exit(2) }
let lo = read("F\(i)Mn") ?? 1200, hi = read("F\(i)Mx") ?? 6000
let rpm = max(lo, min(hi, wanted))       // jamais en dessous du minimum ni au-dessus du maximum
write("Ftst", 1)                          // nécessaire sur les Mac Intel avec puce T2
let okMode = write("F\(i)Md", 1)
let okTarget = write("F\(i)Tg", rpm)
exit(okMode && okTarget ? 0 : 3)
