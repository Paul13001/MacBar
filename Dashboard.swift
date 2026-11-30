// Tableau de bord de MacBar : fenêtre avec vue 3D du Mac, graphiques et toutes les mesures.

import AppKit
import SwiftUI
import SceneKit
import Charts

// MARK: - Modèle

final class DashModel: ObservableObject {
    @Published var s = Stats()
    @Published var d = Details()
    @Published var cpuHist: [Double] = []
    @Published var tempHist: [Double] = []
    @Published var downHist: [Double] = []
    @Published var upHist: [Double] = []
    @Published var helperInstalled = FanControl.isInstalled
    @Published var fanMode: [Int: Int] = [:]        // 0 auto, 1 manuel, 2 max
    @Published var fanTarget: [Int: Double] = [:]
    @Published var installing = false

    func push(_ s: Stats, _ d: Details) {
        self.s = s; self.d = d
        func add(_ a: inout [Double], _ v: Double) { a.append(v); if a.count > 60 { a.removeFirst() } }
        add(&cpuHist, s.cpu * 100)
        add(&tempHist, s.cpuTemp ?? 0)
        add(&downHist, s.down)
        add(&upHist, s.up)
        for f in d.fans where fanMode[f.id] == nil {
            fanMode[f.id] = f.manual ? 1 : 0
            fanTarget[f.id] = f.manual ? f.target : f.rpm
        }
    }

    func setMode(_ fan: FanInfo, _ mode: Int) {
        fanMode[fan.id] = mode
        let target = mode == 2 ? fan.max : (fanTarget[fan.id] ?? fan.min)
        DispatchQueue.global().async {
            if mode == 0 { FanControl.auto(fan: fan.id) } else { FanControl.setRPM(fan: fan.id, rpm: target) }
        }
    }
    func setTarget(_ fan: FanInfo, _ rpm: Double) {
        fanTarget[fan.id] = rpm
        DispatchQueue.global().async { FanControl.setRPM(fan: fan.id, rpm: rpm) }
    }
    func installHelper() {
        installing = true
        FanControl.install { ok in self.installing = false; self.helperInstalled = ok }
    }
}

// MARK: - Couleurs et petits éléments

extension Color {
    static let bg = Color(red: 0.07, green: 0.07, blue: 0.09)
    static let card = Color(white: 1, opacity: 0.055)
    static let line = Color(white: 1, opacity: 0.08)
    static let dim = Color(white: 1, opacity: 0.55)
    static let mGreen = Color(red: 0.36, green: 0.86, blue: 0.52)
    static let mOrange = Color(red: 1.0, green: 0.65, blue: 0.25)
    static let mRed = Color(red: 0.95, green: 0.38, blue: 0.35)
    static let mBlue = Color(red: 0.35, green: 0.68, blue: 1.0)
    static let mPurple = Color(red: 0.72, green: 0.55, blue: 1.0)
    static let mTeal = Color(red: 0.3, green: 0.85, blue: 0.85)
    static func level(_ f: Double, warn: Double = 0.6, bad: Double = 0.85) -> Color { f < warn ? .mGreen : (f < bad ? .mOrange : .mRed) }
    static func temp(_ c: Double) -> Color { c < 60 ? .mGreen : (c < 80 ? .mOrange : .mRed) }
}

struct Card<Content: View>: View {
    let title: String, icon: String, tint: Color
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: icon).foregroundStyle(tint).font(.system(size: 13, weight: .bold))
                Text(title.uppercased()).font(.system(size: 11, weight: .heavy)).tracking(1.1).foregroundStyle(Color.dim)
                Spacer()
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.card))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.line))
    }
}

struct Ring: View {
    let value: Double, color: Color, big: String, small: String
    var size: CGFloat = 96
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.08), lineWidth: 10)
            Circle().trim(from: 0, to: max(0.005, min(1, value)))
                .stroke(AngularGradient(colors: [color.opacity(0.5), color], center: .center), style: .init(lineWidth: 10, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                Text(big).font(.system(size: size * 0.24, weight: .bold, design: .rounded)).monospacedDigit()
                Text(small).font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.dim)
            }
        }.frame(width: size, height: size)
    }
}

struct Meter: View {
    let value: Double, color: Color
    var height: CGFloat = 7
    var body: some View {
        // Sans GeometryReader (beaucoup plus léger) : la barre colorée est mise à l'échelle depuis la gauche
        Capsule().fill(Color.white.opacity(0.08))
            .overlay(alignment: .leading) {
                Capsule().fill(color).scaleEffect(x: max(0.02, min(1, value)), y: 1, anchor: .leading)
            }
            .frame(height: height)
    }
}

struct Row: View {
    let label: String, value: String
    var color: Color = .white
    var body: some View {
        HStack {
            Text(label).foregroundStyle(Color.dim)
            Spacer()
            Text(value).foregroundStyle(color).monospacedDigit().fontWeight(.semibold)
        }.font(.system(size: 12))
    }
}

func ago(_ d: Date) -> String {
    let s = Int(Date().timeIntervalSince(d))
    let days = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    return days > 0 ? "\(days) j \(h) h" : (h > 0 ? "\(h) h \(String(format: "%02d", m))" : "\(m) min")
}

// MARK: - Vue 3D (SceneKit)

final class MacScene {
    let scene = SCNScene()
    private let root = SCNNode()
    private var fans: [SCNNode] = []
    private var fanSpeed: [Double] = []
    private var chip = SCNNode(), gpu = SCNNode()
    private var pipes: [SCNNode] = []
    private var cells: [SCNNode] = []
    private var screen = SCNNode()
    private var glow = SCNNode()

    init() {
        scene.background.contents = NSColor.clear
        scene.rootNode.addChildNode(root)

        func mat(_ c: NSColor, metal: CGFloat = 0, rough: CGFloat = 0.5, emission: NSColor? = nil, alpha: CGFloat = 1) -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.diffuse.contents = c; m.metalness.contents = metal; m.roughness.contents = rough
            if let e = emission { m.emission.contents = e }
            m.transparency = alpha
            m.isDoubleSided = alpha < 1
            return m
        }
        let alu = NSColor(white: 0.62, alpha: 1)

        // Châssis ouvert (seulement les bords) pour voir l'intérieur
        let rimMat = mat(alu, metal: 0.9, rough: 0.3)
        for (w, l, x, z) in [(3.4, 0.06, 0.0, 1.12), (3.4, 0.06, 0.0, -1.12), (0.06, 2.3, 1.67, 0.0), (0.06, 2.3, -1.67, 0.0)] {
            let edge = SCNBox(width: CGFloat(w), height: 0.16, length: CGFloat(l), chamferRadius: 0.02)
            edge.materials = [rimMat]
            let e = SCNNode(geometry: edge); e.position = SCNVector3(x, 0.08, z)
            root.addChildNode(e)
        }
        // Fond
        let floor = SCNBox(width: 3.36, height: 0.02, length: 2.26, chamferRadius: 0.06)
        floor.materials = [mat(NSColor(white: 0.09, alpha: 1), metal: 0.3, rough: 0.7)]
        let floorNode = SCNNode(geometry: floor); floorNode.position.y = 0.01
        root.addChildNode(floorNode)

        // Écran
        let lid = SCNNode(); lid.position = SCNVector3(0, 0.16, -1.15)
        let shell = SCNBox(width: 3.4, height: 2.2, length: 0.06, chamferRadius: 0.06)
        shell.materials = [mat(alu, metal: 0.9, rough: 0.3)]
        let shellNode = SCNNode(geometry: shell); shellNode.position = SCNVector3(0, 1.1, 0)
        let panel = SCNPlane(width: 3.2, height: 2.0)
        panel.materials = [mat(.black, rough: 0.2, emission: NSColor(white: 0.05, alpha: 1))]
        screen = SCNNode(geometry: panel); screen.position = SCNVector3(0, 1.1, 0.031)
        lid.addChildNode(shellNode); lid.addChildNode(screen)
        lid.eulerAngles.x = -0.22
        root.addChildNode(lid)

        // Carte mère
        let board = SCNBox(width: 2.7, height: 0.02, length: 0.95, chamferRadius: 0.02)
        board.materials = [mat(NSColor(red: 0.05, green: 0.22, blue: 0.14, alpha: 1), rough: 0.7)]
        let boardNode = SCNNode(geometry: board); boardNode.position = SCNVector3(0, 0.04, -0.55)
        root.addChildNode(boardNode)

        // Puces (couleur = température)
        let chipGeo = SCNBox(width: 0.4, height: 0.06, length: 0.4, chamferRadius: 0.02)
        chipGeo.materials = [mat(.darkGray, metal: 0.4, rough: 0.3, emission: .green)]
        chip = SCNNode(geometry: chipGeo); chip.position = SCNVector3(-0.25, 0.08, -0.55)
        root.addChildNode(chip)
        let gpuGeo = SCNBox(width: 0.34, height: 0.05, length: 0.34, chamferRadius: 0.02)
        gpuGeo.materials = [mat(.darkGray, metal: 0.4, rough: 0.3, emission: .green)]
        gpu = SCNNode(geometry: gpuGeo); gpu.position = SCNVector3(0.3, 0.075, -0.55)
        root.addChildNode(gpu)
        // Halo de chaleur au-dessus de la puce
        let light = SCNLight(); light.type = .omni; light.intensity = 0
        light.attenuationStartDistance = 0.05; light.attenuationEndDistance = 0.7; light.attenuationFalloffExponent = 2
        glow.light = light; glow.position = SCNVector3(0, 0.4, -0.55)
        root.addChildNode(glow)

        // Ventilateurs + caloducs
        for side in [-1.0, 1.0] {
            let housing = SCNTube(innerRadius: 0.31, outerRadius: 0.34, height: 0.1)
            housing.materials = [mat(NSColor(white: 0.55, alpha: 1), metal: 0.7, rough: 0.35)]
            let h = SCNNode(geometry: housing); h.position = SCNVector3(side * 1.2, 0.07, -0.6)
            root.addChildNode(h)
            let rotor = SCNNode(); rotor.position = h.position
            let hub = SCNCylinder(radius: 0.08, height: 0.09)
            hub.materials = [mat(NSColor(white: 0.15, alpha: 1), metal: 0.5)]
            rotor.addChildNode(SCNNode(geometry: hub))
            for b in 0..<11 {
                let blade = SCNBox(width: 0.22, height: 0.07, length: 0.035, chamferRadius: 0.01)
                blade.materials = [mat(NSColor(white: 0.85, alpha: 1), rough: 0.4)]
                let bn = SCNNode(geometry: blade)
                let a = Double(b) / 11 * .pi * 2
                bn.position = SCNVector3(cos(a) * 0.19, 0, sin(a) * 0.19)
                bn.eulerAngles = SCNVector3(0.35, -a + 0.5, 0)
                rotor.addChildNode(bn)
            }
            root.addChildNode(rotor)
            fans.append(rotor); fanSpeed.append(-1)

            let pipe = SCNCylinder(radius: 0.035, height: 0.85)
            pipe.materials = [mat(NSColor(red: 0.8, green: 0.45, blue: 0.25, alpha: 1), metal: 1, rough: 0.25, emission: .black)]
            let pn = SCNNode(geometry: pipe)
            pn.eulerAngles.z = .pi / 2
            pn.position = SCNVector3(side * 0.62, 0.1, -0.55)
            root.addChildNode(pn); pipes.append(pn)
        }

        // Batterie : 6 cellules (allumées selon la charge)
        for i in 0..<6 {
            let col = i % 3, row = i / 3
            let cell = SCNBox(width: 0.95, height: 0.06, length: 0.42, chamferRadius: 0.03)
            cell.materials = [mat(NSColor(white: 0.18, alpha: 1), metal: 0.3, rough: 0.5, emission: .black)]
            let n = SCNNode(geometry: cell)
            n.position = SCNVector3(Double(col - 1) * 1.02, 0.05, 0.2 + Double(row) * 0.48)
            root.addChildNode(n); cells.append(n)
        }

        // Lumières et caméra
        let amb = SCNNode(); amb.light = SCNLight(); amb.light!.type = .ambient; amb.light!.intensity = 350
        scene.rootNode.addChildNode(amb)
        let key = SCNNode(); key.light = SCNLight(); key.light!.type = .directional; key.light!.intensity = 1100
        key.eulerAngles = SCNVector3(-0.9, 0.5, 0); scene.rootNode.addChildNode(key)
        let rim = SCNNode(); rim.light = SCNLight(); rim.light!.type = .directional; rim.light!.intensity = 500
        rim.light!.color = NSColor(red: 0.6, green: 0.7, blue: 1, alpha: 1)
        rim.eulerAngles = SCNVector3(-0.4, .pi, 0); scene.rootNode.addChildNode(rim)
        let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera!.fieldOfView = 38
        cam.position = SCNVector3(0, 5.2, 5.0); cam.look(at: SCNVector3(0, 0.3, -0.45))
        cam.name = "cam"
        scene.rootNode.addChildNode(cam)

        // Rotation lente de la maquette
        root.runAction(.repeatForever(.sequence([.rotateBy(x: 0, y: 0.45, z: 0, duration: 7),
                                                 .rotateBy(x: 0, y: -0.9, z: 0, duration: 14),
                                                 .rotateBy(x: 0, y: 0.45, z: 0, duration: 7)])))
    }

    static func heat(_ c: Double) -> NSColor {
        // bleu (froid) → vert → orange → rouge (chaud)
        let f = max(0, min(1, (c - 35) / 60))
        if f < 0.33 { return NSColor(red: 0.2, green: 0.6 + f, blue: 1 - f * 2, alpha: 1) }
        if f < 0.66 { return NSColor(red: (f - 0.33) * 3, green: 0.85, blue: 0.2, alpha: 1) }
        return NSColor(red: 1, green: max(0.2, 0.85 - (f - 0.66) * 2), blue: 0.15, alpha: 1)
    }

    func update(_ s: Stats, _ d: Details) {
        let t = s.cpuTemp ?? 40
        let c = Self.heat(t)
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0.8
        chip.geometry?.firstMaterial?.emission.contents = c.withAlphaComponent(1)
        gpu.geometry?.firstMaterial?.emission.contents = Self.heat(s.gpuTemp ?? 40)
        glow.light?.color = c
        glow.light?.intensity = CGFloat(max(0, min(120, (t - 45) * 5)))
        for p in pipes { p.geometry?.firstMaterial?.emission.contents = c.withAlphaComponent(0.35) }
        let b = Double(d.battery.percent > 0 ? d.battery.percent : (s.battery ?? 0)) / 100
        let lit = Int((b * 6).rounded(.up))
        let bc: NSColor = b <= 0.15 ? .systemRed : (b <= 0.3 ? .systemOrange : NSColor(red: 0.3, green: 0.9, blue: 0.5, alpha: 1))
        for (i, cell) in cells.enumerated() {
            cell.geometry?.firstMaterial?.emission.contents = i < lit ? bc.withAlphaComponent(d.battery.charging ? 0.9 : 0.6) : NSColor.black
        }
        SCNTransaction.commit()
        // Ventilateurs : vitesse de rotation proportionnelle aux tr/min (ralentie pour rester lisible)
        let rpms = d.fans.isEmpty ? s.fans.map { $0.rpm } : d.fans.map { $0.rpm }
        for (i, fan) in fans.enumerated() {
            let rpm = i < rpms.count ? rpms[i] : 0
            guard abs(rpm - fanSpeed[i]) > 60 else { continue }
            fanSpeed[i] = rpm
            fan.removeAction(forKey: "spin")
            if rpm > 100 {
                let turnsPerSec = rpm / 60 / 12
                fan.runAction(.repeatForever(.rotateBy(x: 0, y: (i == 0 ? 1 : -1) * .pi * 2, z: 0, duration: 1 / turnsPerSec)), forKey: "spin")
            }
        }
        // L'écran n'est redessiné que si ce qu'il affiche change (envoyer une image à la carte graphique coûte cher)
        let key = "\(Int((s.cpuTemp ?? 0).rounded()))|\(Int(s.cpu * 20))|\(Int(s.memRatio * 100))|" + s.fans.map { "\(Int($0.rpm / 50))" }.joined(separator: ",")
        if key != screenKey {
            screenKey = key
            screen.geometry?.firstMaterial?.emission.contents = screenImage(s, d)
        }
    }
    private var screenKey = ""

    /// Ce qu'affiche l'écran de la maquette.
    private func screenImage(_ s: Stats, _ d: Details) -> Any {
        let img = NSImage(size: NSSize(width: 320, height: 200), flipped: false) { r in
            NSGradient(starting: NSColor(red: 0.05, green: 0.06, blue: 0.12, alpha: 1),
                       ending: NSColor(red: 0.12, green: 0.08, blue: 0.2, alpha: 1))!.draw(in: r, angle: 90)
            func t(_ str: String, _ y: CGFloat, _ size: CGFloat, _ c: NSColor, w: NSFont.Weight = .bold) {
                let a: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: w), .foregroundColor: c]
                let sz = (str as NSString).size(withAttributes: a)
                (str as NSString).draw(at: NSPoint(x: (r.width - sz.width) / 2, y: y), withAttributes: a)
            }
            t("\(Int((s.cpuTemp ?? 0).rounded()))°C", 100, 60, Self.heat(s.cpuTemp ?? 40))
            t("CPU \(Int(s.cpu * 100)) %   ·   RAM \(Int(s.memRatio * 100)) %", 60, 17, .white, w: .semibold)
            t(s.fans.map { "\(Int($0.rpm))" }.joined(separator: " · ") + " tr/min", 35, 14, NSColor(white: 1, alpha: 0.6), w: .medium)
            return true
        }
        // Image déjà dessinée (CGImage) : SceneKit n'a plus à la recalculer
        return img.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? img
    }
}

struct SceneBox: NSViewRepresentable {
    let scene: MacScene
    func makeNSView(context: Context) -> SCNView {
        let v = SCNView()
        v.scene = scene.scene
        v.backgroundColor = .clear
        v.allowsCameraControl = true
        v.antialiasingMode = .multisampling2X
        v.preferredFramesPerSecond = 30   // fluide mais léger
        return v
    }
    func updateNSView(_ v: SCNView, context: Context) {}
}

// MARK: - Cartes

struct HeaderView: View {
    @ObservedObject var m: DashModel
    var body: some View {
        let sys = m.d.system
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "laptopcomputer").font(.system(size: 30, weight: .medium)).foregroundStyle(Color.mTeal)
            VStack(alignment: .leading, spacing: 3) {
                Text("MacBar").font(.system(size: 24, weight: .heavy, design: .rounded))
                Text("\(sys.model) · \(sys.cpuName) · \(sys.cores) cœurs / \(sys.threads) fils · \(Fmt.bytes(sys.memory)) · \(sys.macOS)")
                    .font(.system(size: 12)).foregroundStyle(Color.dim)
            }
            Spacer()
            Chip(text: "Allumé depuis \(ago(sys.bootTime))", color: .mBlue)
            Chip(text: thermalText, color: thermalColor)
        }
    }
    var thermalText: String {
        switch m.d.thermal {
        case .nominal: return "Thermique : normal"
        case .fair: return "Thermique : chaud"
        case .serious: return "Thermique : très chaud"
        case .critical: return "Thermique : critique"
        @unknown default: return "Thermique : ?"
        }
    }
    var thermalColor: Color { [.nominal: Color.mGreen, .fair: .mOrange][m.d.thermal] ?? .mRed }
}

struct Chip: View {
    let text: String, color: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 11, weight: .semibold))
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Capsule().fill(color.opacity(0.14)))
    }
}

struct CPUCard: View {
    @ObservedObject var m: DashModel
    var body: some View {
        Card(title: "Processeur", icon: "cpu", tint: .mGreen) {
            HStack(alignment: .top, spacing: 18) {
                Ring(value: m.s.cpu, color: .level(m.s.cpu), big: "\(Int(m.s.cpu * 100)) %", small: "utilisé")
                VStack(alignment: .leading, spacing: 6) {
                    Row(label: "Charge (1 / 5 / 15 min)", value: String(format: "%.1f · %.1f · %.1f", m.d.load.0, m.d.load.1, m.d.load.2)
                        .replacingOccurrences(of: ".", with: ","))
                    if let t = m.s.cpuTemp { Row(label: "Température", value: "\(Int(t.rounded())) °C", color: .temp(t)) }
                    Chart(Array(m.cpuHist.enumerated()), id: \.offset) { i, v in
                        AreaMark(x: .value("t", i), y: .value("%", v))
                            .foregroundStyle(LinearGradient(colors: [Color.mGreen.opacity(0.45), .clear], startPoint: .top, endPoint: .bottom))
                        LineMark(x: .value("t", i), y: .value("%", v)).foregroundStyle(Color.mGreen).lineStyle(.init(lineWidth: 1.6))
                    }
                    .chartYScale(domain: 0...100).chartXAxis(.hidden)
                    .chartYAxis { AxisMarks(values: [0, 50, 100]) { AxisGridLine().foregroundStyle(Color.line) } }
                    .frame(height: 62)
                }
            }
            // Cœur par cœur
            let cores = m.d.perCore
            if !cores.isEmpty {
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(Array(cores.enumerated()), id: \.offset) { _, v in
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            RoundedRectangle(cornerRadius: 2).fill(Color.level(v).gradient)
                                .frame(height: max(2, 44 * v))
                        }.frame(height: 44)
                    }
                }
                Text("\(cores.count) cœurs logiques").font(.system(size: 10)).foregroundStyle(Color.dim)
            }
        }
    }
}

struct MemoryCard: View {
    @ObservedObject var m: DashModel
    var body: some View {
        let d = m.d, total = max(1, m.s.memTotal)
        let parts: [(String, Double, Color)] = [("Apps", d.memApp, .mBlue), ("Câblée", d.memWired, .mPurple),
                                                ("Compressée", d.memCompressed, .mOrange), ("Cache", d.memCached, .mTeal)]
        Card(title: "Mémoire", icon: "memorychip", tint: .mBlue) {
            HStack(alignment: .top, spacing: 18) {
                Ring(value: m.s.memRatio, color: .level(m.s.memRatio, warn: 0.75, bad: 0.9),
                     big: Fmt.num(m.s.memUsed / 1_073_741_824), small: "Go utilisés")
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 2) {
                        ForEach(parts, id: \.0) { p in
                            RoundedRectangle(cornerRadius: 3).fill(p.2).frame(width: max(2, 250 * p.1 / total))
                        }
                        Spacer(minLength: 0)
                    }.frame(width: 260, height: 12)
                    ForEach(parts, id: \.0) { p in
                        HStack(spacing: 6) {
                            Circle().fill(p.2).frame(width: 7, height: 7)
                            Row(label: p.0, value: Fmt.bytes(p.1))
                        }
                    }
                    Row(label: "Swap", value: Fmt.bytes(m.s.swap))
                    Row(label: "Pression", value: d.memPressure >= 4 ? "Critique" : (d.memPressure >= 2 ? "Tendue" : "Normale"),
                        color: d.memPressure >= 4 ? .mRed : (d.memPressure >= 2 ? .mOrange : .mGreen))
                }
            }
        }
    }
}

struct BatteryCard: View {
    @ObservedObject var m: DashModel
    var body: some View {
        let b = m.d.battery
        let pct = Double(b.percent) / 100
        Card(title: "Batterie", icon: b.charging ? "battery.100.bolt" : "battery.75", tint: .mGreen) {
            HStack(alignment: .top, spacing: 18) {
                Ring(value: pct, color: pct <= 0.15 ? .mRed : (pct <= 0.3 ? .mOrange : .mGreen), big: "\(b.percent) %",
                     small: b.charging ? "en charge" : (b.plugged ? "branché" : "sur batterie"))
                VStack(alignment: .leading, spacing: 6) {
                    Row(label: "Santé", value: "\(Int((b.health * 100).rounded())) % · \(b.condition)",
                        color: b.health >= 0.8 ? .mGreen : (b.health >= 0.6 ? .mOrange : .mRed))
                    Row(label: "Capacité", value: "\(b.maxCapacity) / \(b.designCapacity) mAh")
                    Row(label: "Cycles", value: "\(b.cycles) / \(b.designCycles)")
                    if let mn = b.minutesLeft { Row(label: b.charging ? "Pleine dans" : "Autonomie", value: Fmt.minutes(mn)) }
                    Row(label: "Température", value: Fmt.num(b.temperature) + " °C", color: .temp(b.temperature + 20))
                    Row(label: "Tension · courant", value: "\(Fmt.num(b.voltage, 2)) V · \(Fmt.num(b.amperage, 2)) A")
                    Row(label: b.amperage >= 0 ? "Puissance reçue" : "Consommation", value: "\(Fmt.num(abs(b.watts))) W",
                        color: b.amperage >= 0 ? .mGreen : .white)
                    if let w = b.adapterWatts { Row(label: "Chargeur", value: "\(w) W") }
                }
            }
            Meter(value: Double(b.cycles) / Double(max(1, b.designCycles)), color: .mPurple, height: 5)
            Text("Usure : \(b.cycles) cycles sur les \(b.designCycles) prévus").font(.system(size: 10)).foregroundStyle(Color.dim)
        }
    }
}

struct FansCard: View {
    @ObservedObject var m: DashModel
    var body: some View {
        Card(title: "Ventilateurs", icon: "fanblades.fill", tint: .mTeal) {
            ForEach(m.d.fans) { f in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "fanblades").foregroundStyle(Color.mTeal)
                        Text(m.d.fans.count > 1 ? (f.id == 0 ? "Gauche" : "Droite") : "Ventilateur").fontWeight(.semibold)
                        Spacer()
                        Text(f.rpm < 100 ? "à l'arrêt" : Fmt.rpm(f.rpm)).monospacedDigit().fontWeight(.bold)
                            .foregroundStyle(f.max > 0 && f.rpm / f.max > 0.7 ? Color.mOrange : .white)
                    }.font(.system(size: 13))
                    Meter(value: f.max > 0 ? f.rpm / f.max : 0, color: .mTeal)
                    HStack {
                        Text("min \(Int(f.min))").font(.system(size: 10)).foregroundStyle(Color.dim)
                        Spacer()
                        Text("max \(Int(f.max))").font(.system(size: 10)).foregroundStyle(Color.dim)
                    }
                    if m.helperInstalled {
                        Picker("", selection: Binding(get: { m.fanMode[f.id] ?? 0 }, set: { m.setMode(f, $0) })) {
                            Text("Auto").tag(0); Text("Manuel").tag(1); Text("Max").tag(2)
                        }.pickerStyle(.segmented).labelsHidden()
                        if m.fanMode[f.id] == 1 {
                            HStack {
                                Slider(value: Binding(get: { m.fanTarget[f.id] ?? f.min }, set: { m.fanTarget[f.id] = $0 }),
                                       in: f.min...max(f.min + 100, f.max), step: 100) { editing in
                                    if !editing { m.setTarget(f, m.fanTarget[f.id] ?? f.min) }
                                }
                                Text("\(Int(m.fanTarget[f.id] ?? f.min))").monospacedDigit().font(.system(size: 11, weight: .semibold))
                                    .frame(width: 42, alignment: .trailing)
                            }
                        }
                    }
                }
                .padding(.bottom, 4)
            }
            if !m.helperInstalled {
                Button(action: { m.installHelper() }) {
                    Label(m.installing ? "Installation…" : "Activer le contrôle des ventilateurs", systemImage: "lock.open.fill")
                        .frame(maxWidth: .infinity)
                }.controlSize(.large).disabled(m.installing)
                Text("macOS te demandera ton mot de passe une seule fois. Les vitesses restent entre le min et le max, et tout repasse en automatique quand tu quittes MacBar.")
                    .font(.system(size: 10)).foregroundStyle(Color.dim).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Tout repasse en automatique quand tu quittes MacBar. La protection thermique du Mac reste active.")
                    .font(.system(size: 10)).foregroundStyle(Color.dim)
            }
        }
    }
}

struct SensorsCard: View {
    @ObservedObject var m: DashModel
    var body: some View {
        let groups = ["Processeur", "Carte graphique", "Batterie", "Stockage", "Boîtier", "Autres"]
        Card(title: "Températures · \(m.d.sensors.count) capteurs", icon: "thermometer.medium", tint: .mOrange) {
            Chart(Array(m.tempHist.enumerated()), id: \.offset) { i, v in
                LineMark(x: .value("t", i), y: .value("°C", v)).foregroundStyle(Color.mOrange).interpolationMethod(.catmullRom)
                AreaMark(x: .value("t", i), y: .value("°C", v))
                    .foregroundStyle(LinearGradient(colors: [Color.mOrange.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom))
            }
            .chartYScale(domain: 30...100).chartXAxis(.hidden)
            .chartYAxis { AxisMarks(values: [40, 60, 80, 100]) { v in
                AxisGridLine().foregroundStyle(Color.line)
                AxisValueLabel { Text("\(v.as(Int.self) ?? 0)°").font(.system(size: 9)) }
            } }
            .frame(height: 70)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(groups, id: \.self) { g in
                        let list = m.d.sensors.filter { $0.group == g }
                        if !list.isEmpty {
                            Text(g.uppercased()).font(.system(size: 9, weight: .heavy)).tracking(1).foregroundStyle(Color.dim).padding(.top, 4)
                            ForEach(list) { s in
                                HStack(spacing: 8) {
                                    Text(s.name).font(.system(size: 11)).frame(width: 150, alignment: .leading).lineLimit(1)
                                    Meter(value: (s.value - 20) / 80, color: .temp(s.value), height: 5)
                                    Text("\(Int(s.value.rounded()))°").font(.system(size: 11, weight: .bold)).monospacedDigit()
                                        .foregroundStyle(Color.temp(s.value)).frame(width: 32, alignment: .trailing)
                                }
                            }
                        }
                    }
                }
            }.frame(height: 230)
        }
    }
}

struct IOCard: View {
    @ObservedObject var m: DashModel
    var body: some View {
        Card(title: "Réseau · disque · graphique", icon: "arrow.up.arrow.down", tint: .mPurple) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("↓ " + Fmt.rate(m.s.down)).font(.system(size: 17, weight: .bold)).foregroundStyle(Color.mBlue).monospacedDigit()
                    Text("↑ " + Fmt.rate(m.s.up)).font(.system(size: 17, weight: .bold)).foregroundStyle(Color.mPurple).monospacedDigit()
                }
                Chart {
                    ForEach(Array(m.downHist.enumerated()), id: \.offset) { i, v in
                        LineMark(x: .value("t", i), y: .value("o/s", v), series: .value("s", "↓")).foregroundStyle(Color.mBlue)
                    }
                    ForEach(Array(m.upHist.enumerated()), id: \.offset) { i, v in
                        LineMark(x: .value("t", i), y: .value("o/s", v), series: .value("s", "↑")).foregroundStyle(Color.mPurple)
                    }
                }.chartXAxis(.hidden).chartYAxis(.hidden).frame(height: 50)
            }
            Row(label: "Depuis le démarrage", value: "↓ \(Fmt.bytes(m.d.netTotalDown))  ↑ \(Fmt.bytes(m.d.netTotalUp))")
            if let ip = m.d.ip { Row(label: "Adresse IP locale", value: ip) }
            Divider().overlay(Color.line)
            let used = max(0, m.d.diskTotal - m.d.diskFree)
            Row(label: "Disque", value: "\(Fmt.bytes(used)) / \(Fmt.bytes(m.d.diskTotal))")
            Meter(value: m.d.diskTotal > 0 ? used / m.d.diskTotal : 0, color: .level(m.d.diskTotal > 0 ? used / m.d.diskTotal : 0, warn: 0.8, bad: 0.92))
            Row(label: "Lecture · écriture", value: "\(Fmt.rate(m.d.diskRead)) · \(Fmt.rate(m.d.diskWrite))")
            if !m.d.gpus.isEmpty {
                Divider().overlay(Color.line)
                ForEach(m.d.gpus) { g in
                    HStack(spacing: 8) {
                        Text(g.name).font(.system(size: 11)).lineLimit(1).frame(width: 170, alignment: .leading)
                        Meter(value: g.usage, color: .level(g.usage), height: 6)
                        Text("\(Int(g.usage * 100)) %").font(.system(size: 11, weight: .bold)).monospacedDigit().frame(width: 38, alignment: .trailing)
                    }
                }
            }
        }
    }
}

/// Icônes d'apps gardées en mémoire (les recharger à chaque mise à jour coûte cher).
enum IconCache {
    static var icons: [pid_t: NSImage] = [:]
    static func icon(_ pid: pid_t) -> NSImage? {
        if let i = icons[pid] { return i }
        guard let app = NSRunningApplication(processIdentifier: pid), let i = app.icon else { return nil }
        let small = NSImage(size: NSSize(width: 36, height: 36), flipped: false) { r in i.draw(in: r); return true }
        icons[pid] = small
        return small
    }
}

struct ProcessCard: View {
    @ObservedObject var m: DashModel
    var body: some View {
        Card(title: "Apps les plus gourmandes", icon: "flame.fill", tint: .mRed) {
            ForEach(Array(m.s.procs.prefix(8).enumerated()), id: \.offset) { _, p in
                let app = NSRunningApplication(processIdentifier: p.pid)
                HStack(spacing: 8) {
                    if let icon = IconCache.icon(p.pid) { Image(nsImage: icon).resizable().frame(width: 18, height: 18) }
                    else { Image(systemName: "gearshape").frame(width: 18, height: 18).foregroundStyle(Color.dim) }
                    Text(p.name).font(.system(size: 12, weight: .medium)).lineLimit(1).frame(width: 150, alignment: .leading)
                    Meter(value: p.cpu / 100, color: .level(p.cpu / 100, warn: 0.3, bad: 0.8), height: 6)
                    Text("\(Int(p.cpu.rounded())) %").font(.system(size: 11, weight: .bold)).monospacedDigit().frame(width: 40, alignment: .trailing)
                    Text(Fmt.bytes(p.mem)).font(.system(size: 11)).foregroundStyle(Color.dim).monospacedDigit().frame(width: 58, alignment: .trailing)
                    if let app, app.bundleIdentifier != Bundle.main.bundleIdentifier {
                        Button { app.terminate() } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(Color.dim).help("Quitter \(p.name)")
                    } else { Color.clear.frame(width: 14) }
                }
            }
        }
    }
}

struct Scene3DCard: View {
    @ObservedObject var m: DashModel
    let scene: MacScene
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            RadialGradient(colors: [Color(red: 0.16, green: 0.12, blue: 0.24), .clear], center: .center, startRadius: 10, endRadius: 330)
            if !CommandLine.arguments.contains("--no3d") { SceneBox(scene: scene) }
            HStack(spacing: 8) {
                Chip(text: "Puce \(Int((m.s.cpuTemp ?? 0).rounded()))°", color: .temp(m.s.cpuTemp ?? 0))
                Chip(text: m.s.fans.map { "\(Int($0.rpm))" }.joined(separator: " / ") + " tr/min", color: .mTeal)
                Chip(text: "Batterie \(m.d.battery.percent) %", color: .mGreen)
                Spacer()
                Text("Glisse pour tourner · pince pour zoomer").font(.system(size: 10)).foregroundStyle(Color.dim)
            }.padding(12)
        }
        .frame(height: 400)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.card))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.line))
    }
}

let hiddenCards = Set((ProcessInfo.processInfo.environment["MACBAR_HIDE"] ?? "").split(separator: ",").map(String.init))
func shown(_ n: String) -> Bool { !hiddenCards.contains(n) }

struct DashboardView: View {
    @ObservedObject var m: DashModel
    let scene: MacScene
    static let half: CGFloat = 416
    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                HeaderView(m: m)
                HStack(alignment: .top, spacing: 14) {
                    VStack(spacing: 14) {
                        if shown("3d") { Scene3DCard(m: m, scene: scene) }
                        if shown("fans") { FansCard(m: m) }
                        if shown("procs") { ProcessCard(m: m) }
                    }.frame(width: 560)
                    VStack(spacing: 14) {
                        // Largeurs fixes : évite que SwiftUI recalcule la mise en page en boucle
                        HStack(alignment: .top, spacing: 14) {
                            if shown("cpu") { CPUCard(m: m).frame(width: Self.half) }
                            if shown("mem") { MemoryCard(m: m).frame(width: Self.half) }
                        }
                        HStack(alignment: .top, spacing: 14) {
                            if shown("batt") { BatteryCard(m: m).frame(width: Self.half) }
                            if shown("io") { IOCard(m: m).frame(width: Self.half) }
                        }
                        if shown("sensors") { SensorsCard(m: m).frame(width: Self.half * 2 + 14) }
                    }
                }
            }
            .padding(20)
        }
        .background(Color.bg)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Fenêtre

final class DashboardWindow: NSObject, NSWindowDelegate {
    let model = DashModel()
    let scene = MacScene()
    let details = DetailMonitor()
    private var window: NSWindow?
    var isOpen: Bool { window?.isVisible == true }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1460, height: 900),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "MacBar"
            w.titlebarAppearsTransparent = true
            w.appearance = NSAppearance(named: .darkAqua)
            w.backgroundColor = NSColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1)
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 1460, height: 640)
            w.maxSize = NSSize(width: 1460, height: 4000)
            w.contentView = NSHostingView(rootView: DashboardView(m: model, scene: scene))
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Appelé à chaque rafraîchissement (toutes les 2 s) quand la fenêtre est ouverte.
    func refresh(_ s: Stats) {
        guard isOpen else { return }
        details.sample()
        model.push(s, details.d)
        scene.update(s, details.d)
    }

    /// Photo de la fenêtre (pour vérifier le rendu), 3D comprise.
    func snapshot(to path: String) {
        guard let v = window?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        let img = NSImage(size: v.bounds.size); img.addRepresentation(rep)
        func find(_ x: NSView) -> SCNView? { (x as? SCNView) ?? x.subviews.lazy.compactMap(find).first }
        if let scn = find(v) {
            let shot = scn.snapshot()
            var r = scn.convert(scn.bounds, to: v)
            if v.isFlipped { r.origin.y = v.bounds.height - r.maxY }
            img.lockFocus(); shot.draw(in: r); img.unlockFocus()
        }
        if let tiff = img.tiffRepresentation, let b = NSBitmapImageRep(data: tiff) {
            try? b.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}
