import Network
import SwiftUI
import UniformTypeIdentifiers

@main struct DuoInstallerApp: App { var body: some Scene { WindowGroup { Home() } } }

@MainActor final class Model: ObservableObject {
    @Published var games: [Game] = []
    @Published var notes: [String] = []
    @Published var job: Job?
    @Published var mac: String?
    @Published var connected = false
    @Published var paired = false
    @Published var loading = false
    @Published var message: String?
    private var browser: NWBrowser?, place: NWEndpoint?, key: Data?, timer: Timer?, misses = 0, asking = false
    private let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("mac.json")

    func wake() {
        readKey(); browser?.cancel(); misses = 0
        let b = NWBrowser(for: .bonjour(type: Wire.service, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] r, _ in let e = r.first?.endpoint; Task { @MainActor in
            guard let self else { return }; self.place = e
            if e == nil { self.connected = false } else { self.load() } } }
        b.start(queue: .main); browser = b
        timer?.invalidate(); timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
    }
    func offer(_ o: Offer, _ done: @escaping @MainActor (Reply?) -> Void) { ask(Ask(cmd: "offer", offer: o), timeout: 40, done) }
    func cloud(fresh: Bool, _ done: @escaping @MainActor (Reply?) -> Void) { ask(Ask(cmd: "cloud", id: fresh ? "fresh" : nil), timeout: 40, done) }
    func sleep() { timer?.invalidate(); browser?.cancel(); browser = nil; UIApplication.shared.isIdleTimerDisabled = false }
    private func readKey() {
        guard let d = try? Data(contentsOf: file), let p = try? JSONDecoder().decode(Pairing.self, from: d) else { return }
        key = p.key; mac = p.mac; paired = true
    }
    private func ask(_ a: Ask, timeout: Double = 10, _ done: @escaping @MainActor (Reply?) -> Void) {
        guard let place, let key else { return done(nil) }
        Wire.ask(place, key, a, timeout: timeout) { r in Task { @MainActor in done(r) } }
    }
    func load() {
        guard !loading, place != nil, key != nil else { return }
        loading = true
        ask(Ask(cmd: "list"), timeout: 40) { r in
            self.loading = false
            guard let r else { self.connected = false; return }
            self.connected = true; self.games = r.games ?? []; self.notes = r.notes ?? []; self.show(r.job)
        }
    }
    private func tick() {
        if !paired { readKey(); if paired { load() }; return }
        guard !asking, !loading, place != nil else { return }
        if !connected { return load() }
        asking = true
        ask(Ask(cmd: "status"), timeout: 5) { r in
            self.asking = false
            guard let r else { self.misses += 1; if self.misses > 2 { self.connected = false }; return }
            self.misses = 0; let was = self.job; self.show(r.job)
            if was?.state == .installing, r.job?.state != .installing { self.load() }
        }
    }
    private func show(_ j: Job?) { job = j; UIApplication.shared.isIdleTimerDisabled = j?.state == .installing }
    func install(_ g: Game) {
        let need = g.fileSize + g.unpackedSize
        guard free > need else { message = "Not enough space. To be safe, this needs about \(size(need)) free, and the phone has \(size(free))."; return }
        ask(Ask(cmd: "install", id: g.id), timeout: 45) { r in
            guard let r else { self.message = "The Mac didn't answer. Check the helper before you try again."; return }
            if let e = r.error { self.message = e }; if let j = r.job { self.show(j) }
        }
    }
    var free: UInt64 {
        let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return UInt64(max(0, v?.volumeAvailableCapacityForImportantUsage ?? 0))
    }
}
func size(_ n: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file) }

/// Which sections are on. Off only hides and pauses a section; its settings stay.
enum Show {
    static let drive = "showDrive", cloud = "showCloud", mac = "showMac"
    static func on(_ k: String) -> Bool { UserDefaults.standard.object(forKey: k) as? Bool ?? true }
}
struct SectionSwitches: View {
    @ObservedObject var d: Drive
    @AppStorage(Show.drive) var drive = true
    @AppStorage(Show.cloud) var cloud = true
    @AppStorage(Show.mac) var mac = true
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: $drive) { Label("Drive in this phone", systemImage: "externaldrive") }
                    Toggle(isOn: $cloud) { Label("Google Drive", systemImage: "cloud") }
                    Toggle(isOn: $mac) { Label("Your Mac", systemImage: "laptopcomputer") }
                } footer: { Text(d.active == nil ? "Off only hides a section. Your folder, sign-in and picked apps are kept." : "You can change this when the app that is being sent is done.") }
                    .disabled(d.active != nil)
            }
            .navigationTitle("Sections").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
}

struct Home: View {
    @AppStorage(Show.drive) var showDrive = true
    @AppStorage(Show.cloud) var showCloud = true
    @AppStorage(Show.mac) var showMac = true
    @State var switches = false
    @StateObject var m = Model()
    @State var chosen: Game?
    @StateObject var d = Drive()
    @State var picking = false
    @Environment(\.scenePhase) var phase
    var body: some View {
        NavigationStack {
            List {
                Section {
                    if !m.paired { Label("Open Duo Installer Helper on your Mac and click Pair My Phone.", systemImage: "link") }
                    else if m.connected { Label("Connected to \(m.mac ?? "your Mac")", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    else { Label("Looking for \(m.mac ?? "your Mac"). Open Duo Installer Helper there, on the same Wi-Fi.", systemImage: "wifi") }
                    LabeledContent("Free on this phone", value: size(m.free))
                }
                if let j = m.job { Section { JobView(j: j) } }
                if showDrive { DriveSection(d: d, m: m, picking: $picking) }
                if showCloud { CloudSection(d: d, m: m) }
                if showMac { Section("From your Mac") {
                    ForEach(m.games) { g in row(g) }
                    if m.loading && m.games.isEmpty { ProgressView() }
                    ForEach(m.notes, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange) }
                } }
                if !showDrive && !showCloud && !showMac { Section { Text("All sections are off. Turn one on with the button at the top.").foregroundStyle(.secondary) } }
            }
            .navigationTitle("Duo Installer")
            .toolbar { Button("Sections", systemImage: "switch.2") { switches = true } }
            .sheet(isPresented: $switches) { SectionSwitches(d: d) }
            .onChange(of: showDrive) { _, on in if on { d.scan() } }
            .onChange(of: showCloud) { _, on in if on { d.scanCloud(m) } }
            .refreshable { m.load(); d.check(); d.scan(); d.scanCloud(m) }
            .onChange(of: m.connected, initial: true) { _, on in if on { d.scanCloud(m) } }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { if case .success(let u) = $0 { d.open(u) } }
            .alert("Duo Installer", isPresented: Binding(get: { m.message != nil }, set: { if !$0 { m.message = nil } })) { Button("OK") {} } message: { Text(m.message ?? "") }
            .alert(chosen.map { "\($0.name) \($0.version)" } ?? "", isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }), presenting: chosen) { g in
                Button(verb(g)) { m.install(g) }; Button("Cancel", role: .cancel) {}
            } message: { g in Text(g.installed == nil ? "Your Mac will send \(size(g.fileSize)) to this phone." : "Your Mac will send \(size(g.fileSize)) and install over the copy you have. Close the game first.") }
            .onChange(of: phase, initial: true) { _, p in d.phase(p); if p == .active { m.wake() } else if p == .background { m.sleep() } }
        }
    }
    func verb(_ g: Game) -> String { g.installed == nil ? "Install" : g.installed == g.version ? "Reinstall" : "Update" }
    func row(_ g: Game) -> some View {
        HStack(spacing: 12) {
            Group { if let d = g.icon, let i = UIImage(data: d) { Image(uiImage: i).resizable() } else { Image(systemName: "app.dashed").resizable().padding(10).foregroundStyle(.secondary) } }
                .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 3) {
                Text(g.name).font(.headline)
                Text("\(g.version) · \(size(g.fileSize))").font(.subheadline).foregroundStyle(.secondary)
                if let p = g.problem { Text(p).font(.caption).foregroundStyle(.orange) }
                else if let v = g.installed { Text(v == g.version ? "On this phone" : "On this phone: \(v)").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            Button(verb(g)) { chosen = g }.buttonStyle(.bordered).buttonBorderShape(.capsule).disabled(!m.connected || g.problem != nil || m.job?.state == .installing)
        }.padding(.vertical, 4)
    }
}
struct JobView: View {
    let j: Job
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch j.state {
            case .installing:
                Text("Installing \(j.name)").font(.headline)
                if let p = j.percent { ProgressView(value: p, total: 100) } else { ProgressView().progressViewStyle(.linear) }
                HStack { if let p = j.percent { Text("\(Int(p))%") }; Text(j.started, style: .timer) }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            case .done: Label("\(j.name) \(j.version) is installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Label("\(j.name) didn't install", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if let t = j.message { Text(t).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
