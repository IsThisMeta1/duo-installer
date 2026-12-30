import AppKit
import Network
import SwiftUI
import UniformTypeIdentifiers

func bytes(_ n: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file) }
/// Written by setup.sh, so nothing personal is in the source.
struct Config: Decodable { var device: String, phoneApp: String, folder: String, blocked: [String]? }
let config: Config = {
    guard let u = Bundle.main.url(forResource: "config", withExtension: "json"), let d = try? Data(contentsOf: u), let c = try? JSONDecoder().decode(Config.self, from: d) else { fatalError("Run setup.sh first") }
    return c
}()
let duo = config.device, phoneApp = config.phoneApp

final class Helper: ObservableObject {
    @Published var games: [Game] = []
    @Published var notes: [String] = []
    @Published var job: Job?
    @Published var status = "Starting…"
    @Published var pairing = false
    @Published var paired = UserDefaults.standard.bool(forKey: "paired")
    @Published var folders: [URL] = []
    /// Off only stops offering these to the phone; folders, sign-in and picked apps are kept.
    static let macGames = "offerMac", cloudGames = "offerCloud"
    static func offers(_ k: String) -> Bool { UserDefaults.standard.object(forKey: k) as? Bool ?? true }
    private let q = DispatchQueue(label: "helper"), work = DispatchQueue(label: "install"), reading = DispatchQueue(label: "scan")
    private var listener: NWListener?, key = Data(), files: [String: URL] = [:], cache: [String: IPA] = [:]
    private let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Duo Installer Helper")
    private var lastJob: Job?, installed: [String: String]?, installedAt = Date.distantPast, activity: NSObjectProtocol?
    private(set) lazy var google = Google(support)
    var mac: String { Host.current().localizedName ?? "Mac" }

    init() {
        do { try loadKey(); _ = google; try listen(); try serveWeb() } catch { status = "Couldn't start: \(error.localizedDescription)" }
        reading.async { _ = self.list() }
    }
    func log(_ t: String) {
        let u = support.appendingPathComponent("helper.log"), d = Data("\(Date().formatted(.iso8601)) \(t)\n".utf8)
        if let h = try? FileHandle(forWritingTo: u) { _ = try? h.seekToEnd(); try? h.write(contentsOf: d); try? h.close() } else { try? d.write(to: u) }
    }
    private func loadKey() throws {
        let fm = FileManager.default, u = support.appendingPathComponent("key")
        try fm.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let d = try? Data(contentsOf: u), d.count == 32 { key = d; return }
        var b = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &b) == errSecSuccess else { throw InstallError("No random numbers") }
        key = Data(b)
        guard fm.createFile(atPath: u.path, contents: key, attributes: [.posixPermissions: 0o600]) else { throw InstallError("Couldn't save the pairing key") }
    }
    private func listen() throws {
        let l = try NWListener(using: Wire.params(key))
        l.service = .init(name: "Duo Installer", type: Wire.service)
        l.stateUpdateHandler = { s in DispatchQueue.main.async { switch s {
            case .ready: self.status = "Ready"
            case .failed(let e), .waiting(let e): self.status = "Network problem: \(e.localizedDescription)"
            default: break } } }
        l.newConnectionHandler = { c in
            c.start(queue: self.q)
            self.q.asyncAfter(deadline: .now() + 60) { c.cancel() }
            Wire.receive(c, Ask.self, limit: 64 << 10) { a in
                guard let a else { return c.cancel() }
                DispatchQueue.main.async { if !self.paired { self.paired = true; UserDefaults.standard.set(true, forKey: "paired") } }
                self.answer(a) { r in Wire.send(c, r) { _ in c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in }) } }
            }
        }
        l.start(queue: q); listener = l
    }
    private var web: Server?
    private func serveWeb() throws {
        guard let u = Bundle.main.url(forResource: "mac", withExtension: "p12"), let h = Bundle.main.url(forResource: "host", withExtension: "txt"),
              let host = try? String(contentsOf: h, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        let s = Server(port: Server.macPort, host: host, local: false)
        try s.start(identity: Server.identity(p12: Data(contentsOf: u), password: "duo").0); web = s
    }
    private func answer(_ a: Ask, _ done: @escaping (Reply) -> Void) {   // on q
        switch a.cmd {
        case "status": done(Reply(mac: mac, job: lastJob))
        case "list": let j = lastJob
            guard Helper.offers(Helper.macGames) else { return done(Reply(mac: mac, games: [], notes: ["Turned off in Duo Installer Helper on your Mac."], job: j)) }
            reading.async { let (g, n) = self.list(); done(Reply(mac: self.mac, games: g, notes: n, job: j)) }
        case "install":
            guard Helper.offers(Helper.macGames) else { return done(Reply(error: "Apps on the Mac are turned off in the helper.")) }
            guard let id = a.id else { return done(Reply(error: "No game chosen")) }
            guard lastJob?.state != .installing else { return done(Reply(job: lastJob, error: "Another install is still running.")) }
            guard let u = files[id] else { return done(Reply(error: "That game isn't in the folder any more. Pull down to refresh.")) }
            set(Job(id: id, name: id, version: "", state: .installing, started: Date()))   // claims the slot
            work.async { self.install(id, u) { r in done(r) } }
        case "cloud":
            guard Helper.offers(Helper.cloudGames) else { return done(Reply(error: "Turned off in Duo Installer Helper on your Mac.")) }
            google.list(fresh: a.id == "fresh") { p, e in done(Reply(error: e, cloud: p)) }
        case "offer":
            guard let o = a.offer, UUID(uuidString: o.token) != nil, o.name.count < 200, o.version.count < 50 else { return done(Reply(error: "Unknown request")) }
            guard let web else { return done(Reply(error: "The helper's certificate is missing.")) }
            if let p = Helper.refused(o.bundleID) { return done(Reply(error: p)) }
            reading.async {
                if let v = self.phoneApps()?[o.bundleID], v.compare(o.version, options: .numeric) == .orderedDescending { return done(Reply(error: "Your phone has a newer version (\(v))")) }
                self.log("info file for \(o.bundleID) \(o.version)")
                done(Reply(link: web.offerManifest(token: o.token, bundleID: o.bundleID, version: o.version, name: o.name), web: web.host))
            }
        default: done(Reply(error: "Unknown request"))
        }
    }
    private func set(_ j: Job?) { lastJob = j; DispatchQueue.main.async { self.job = j } }   // on q

    // MARK: games
    private func roots() -> [URL] {
        let fm = FileManager.default; var r: [URL] = []
        if let p = UserDefaults.standard.string(forKey: "folder") { r.append(URL(fileURLWithPath: p)) }
        r.append(URL(fileURLWithPath: config.folder))
        var seen = Set<String>()
        return r.filter { fm.fileExists(atPath: $0.path) && seen.insert($0.path).inserted }
    }
    /// Why a game can't be installed, or nil when it can.
    static func refused(_ bid: String) -> String? {
        if bid.range(of: "^[A-Za-z0-9][A-Za-z0-9.-]*$", options: .regularExpression) == nil || bid.contains("..") { return "Unusual app ID" }
        if bid == phoneApp || (config.blocked ?? []).contains(bid) { return "This app isn't installed from here" }
        return nil
    }
    static func problem(_ i: IPA, modified: Date, installed: String?) -> String? {
        if let p = refused(i.bundleID) { return p }
        if !i.signed { return "Not signed yet" }
        if i.expired { return "Its signature has expired" }
        if Date().timeIntervalSince(modified) < 20 { return "Still being copied" }
        if let v = installed, v.compare(i.version, options: .numeric) == .orderedDescending { return "Your phone has a newer version (\(v))" }
        return nil
    }
    private func modified(_ u: URL) -> (UInt64, Date) {
        let a = try? FileManager.default.attributesOfItem(atPath: u.path)
        return (a?[.size] as? UInt64 ?? 0, max(a?[.modificationDate] as? Date ?? .now, (try? u.resourceValues(forKeys: [.attributeModificationDateKey]))?.attributeModificationDate ?? .distantPast))
    }
    private func list() -> ([Game], [String]) {   // on reading
        var out: [Game] = [], bad: [String] = [], map: [String: URL] = [:]; let r = roots(), on = phoneApps()
        for root in r {
            for n in ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted() where n.lowercased().hasSuffix(".ipa") && !n.hasPrefix(".") {
                let u = root.appendingPathComponent(n), (size, date) = modified(u), k = "\(u.path)|\(size)|\(date.timeIntervalSince1970)"
                do {
                    let i = try cache[k] ?? IPA(url: u); cache[k] = i
                    if out.contains(where: { $0.bundleID == i.bundleID && $0.version == i.version && $0.problem == nil }) { continue }
                    out.removeAll { $0.bundleID == i.bundleID && $0.version == i.version }
                    let v = on?[i.bundleID]
                    out.append(Game(id: u.path, name: i.name, bundleID: i.bundleID, version: i.version, fileSize: i.fileSize, unpackedSize: i.unpackedSize,
                                    problem: Helper.problem(i, modified: date, installed: v), expires: i.expires, icon: i.icon, installed: v))
                    map[u.path] = u
                } catch { bad.append("\(n): not ready yet (still copying, or damaged)") }
            }
        }
        if r.isEmpty { bad.append("The folder with your signed apps wasn't found.") }
        if on == nil { bad.append("The Mac can't see your phone's app list right now.") }
        out.sort { ($0.name.lowercased(), $0.version) < ($1.name.lowercased(), $1.version) }
        q.async { self.files = map }
        DispatchQueue.main.async { self.games = out; self.notes = bad; self.folders = r }
        return (out, bad)
    }
    func refresh() { reading.async { self.installedAt = .distantPast; _ = self.list() } }

    // MARK: Apple's tool
    @discardableResult private func run(_ args: [String], timeout: Double) -> (Int32, String) {
        let p = Process(), o = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["devicectl"] + args
        p.standardOutput = o; p.standardError = o; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let stop = DispatchWorkItem { p.terminate() }; DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
        var all = Data()
        while true { let d = o.fileHandleForReading.availableData; if d.isEmpty { break }; all.append(d) }
        p.waitUntilExit(); stop.cancel()
        return (p.terminationStatus, String(decoding: all, as: UTF8.self))
    }
    private func phoneApps(fresh: Bool = false) -> [String: String]? {
        if !fresh, let i = installed, Date().timeIntervalSince(installedAt) < 20 { return i }
        let f = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json"); defer { try? FileManager.default.removeItem(at: f) }
        guard run(["device", "info", "apps", "--device", duo, "--timeout", "20", "--json-output", f.path], timeout: 25).0 == 0,
              let d = try? Data(contentsOf: f), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let a = (j["result"] as? [String: Any])?["apps"] as? [[String: Any]] else { return nil }
        var m: [String: String] = [:]; for x in a { if let b = x["bundleIdentifier"] as? String { m[b] = x["version"] as? String ?? "" } }
        if !fresh { installed = m; installedAt = Date() }
        return m
    }
    private func install(_ id: String, _ u: URL, _ reply: @escaping (Reply) -> Void) {   // on work
        func fail(_ t: String, _ j: Job?) { log("failed: \(t)"); q.async { var k = j ?? self.lastJob; k?.state = .failed; k?.ended = Date(); k?.message = t; self.set(k) } }
        let ipa: IPA
        do { ipa = try IPA(url: u) } catch { fail("This file isn't ready: \(error.localizedDescription)", nil); return reply(Reply(error: "This file isn't ready: \(error.localizedDescription)")) }
        guard let before = phoneApps(fresh: true) else {
            let t = "The Mac can't reach your phone. Unlock it and check that both are on the same Wi-Fi."; fail(t, nil); return reply(Reply(error: t)) }
        if let p = Helper.problem(ipa, modified: modified(u).1, installed: before[ipa.bundleID]) { fail(p, nil); return reply(Reply(error: p)) }
        var j = Job(id: id, name: ipa.name, version: ipa.version, state: .installing, started: Date())
        q.async { self.set(j); reply(Reply(job: j)) }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Installing a game")
        defer { activity.map(ProcessInfo.processInfo.endActivity); activity = nil }
        log("install \(ipa.bundleID) \(ipa.version) over \(before[ipa.bundleID] ?? "nothing")")
        j.message = "Getting the game ready on your Mac"; let ready = j; q.async { self.set(ready) }
        let finished = DispatchSemaphore(value: 0), watcher = DispatchGroup()
        DispatchQueue.global().async(group: watcher) {   // the only code that changes the job until it is joined below
            var k = ready, first: (Date, UInt64)?
            while finished.wait(timeout: .now() + 1) == .timedOut {
                guard let at = SendProgress.position(of: u.path), at > 4 << 20 else { continue }
                if first == nil { first = (Date(), at) }
                let pc = min(99, Double(at) / Double(max(ipa.fileSize, 1)) * 100); guard pc >= k.percent ?? 0 else { continue }
                k.percent = pc
                if at >= ipa.fileSize - 1 << 20 { k.message = "Sent. Your phone is finishing the install." }
                else {
                    k.message = "Sent \(bytes(at)) of \(bytes(ipa.fileSize))"
                    let t = -first!.0.timeIntervalSinceNow, moved = Double(at - min(at, first!.1))
                    if t > 10, moved > 0 { let left = Double(ipa.fileSize - at) / (moved / t); k.message! += left < 60 ? " · less than a minute left" : " · about \(Int((left / 60).rounded(.up))) min left" }
                }
                let now = k; self.q.async { self.set(now) }
            }
        }
        let (code, out) = run(["device", "install", "app", "--device", duo, u.path], timeout: 4 * 3600)
        finished.signal(); watcher.wait(); j.message = nil
        log("exit \(code): \(out.suffix(3000))")
        guard code == 0 else {
            let line = out.components(separatedBy: .newlines).first { $0.contains("ERROR") || $0.lowercased().contains("error:") } ?? "Apple's tool stopped (\(code))."
            if out.contains("requested cancellation") { return fail("The install was cancelled on the phone.", j) }
            return fail(line.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression).filter { !$0.isASCII || $0.asciiValue! >= 32 }, j)
        }
        let now = phoneApps(fresh: true)
        if let now, now[ipa.bundleID] != ipa.version { return fail("The install finished, but the phone doesn't list version \(ipa.version).", j) }
        clean(ipa.bundleID)
        j.state = .done; j.ended = Date(); j.percent = 100; j.message = now == nil ? "Installed, but I couldn't double-check it." : nil
        let k = j; q.async { self.set(k) }
        reading.async { self.installedAt = .distantPast; _ = self.list() }
    }
    /// Removes only the leftover copy of the game that was just installed.
    private func clean(_ bid: String) {
        let u = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Containers/com.apple.CoreDevice.CoreDeviceService/Data/Library/Caches/AppInstallationBinaryDeltas/\(bid)")
        guard FileManager.default.fileExists(atPath: u.path) else { return log("no leftover copy") }
        do { try FileManager.default.removeItem(at: u); log("cleared leftover copy of \(bid)") } catch { log("couldn't clear leftover copy: \(error.localizedDescription)") }
    }
    /// Puts the key straight into the phone app through Apple's own developer connection, so there is no code to type.
    func pair() {
        pairing = true
        work.async {
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("mac.json")
            var t = "Couldn't prepare the pairing."
            if let d = try? JSONEncoder().encode(Pairing(key: self.key, mac: self.mac)), FileManager.default.createFile(atPath: f.path, contents: d, attributes: [.posixPermissions: 0o600]) {
                let r = self.run(["device", "copy", "to", "--device", duo, "--domain-type", "appDataContainer", "--domain-identifier", phoneApp, "--source", f.path, "--destination", "Documents/mac.json", "--timeout", "30"], timeout: 40)
                self.log("pair exit \(r.0)")
                t = r.0 == 0 ? "Paired. Open Duo Installer on your phone." : "Couldn't reach the phone. Unlock it and try again."
            }
            try? FileManager.default.removeItem(at: f)
            DispatchQueue.main.async { self.pairing = false; self.status = t }
        }
    }
    func chooseFolder() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.prompt = "Use This Folder"
        if p.runModal() == .OK, let u = p.url { UserDefaults.standard.set(u.path, forKey: "folder"); refresh() }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    static var busy: () -> Bool = { false }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { !Delegate.busy() }
    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        guard Delegate.busy() else { return .terminateNow }
        let a = NSAlert(); a.messageText = "A game is still installing"; a.informativeText = "Quitting now may stop it."
        a.addButton(withTitle: "Keep Installing"); a.addButton(withTitle: "Quit Anyway")
        return a.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}
@main struct HelperApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var d
    @StateObject var h = Helper()
    var body: some Scene { Window("Duo Installer Helper", id: "main") { Panel(h: h).frame(minWidth: 460, minHeight: 420).onAppear { Delegate.busy = { h.job?.state == .installing } } } }
}
struct GoogleRow: View {
    @ObservedObject var g: Google
    @AppStorage(Helper.cloudGames) var on = true
    var body: some View {
        HStack {
            Label(on ? "Google Drive: \(g.text)" : "Google Drive: off", systemImage: "cloud").font(.callout).foregroundStyle(on ? .primary : .secondary); Spacer()
            Button(g.busy ? "Start Again" : g.connected ? "Add Apps…" : "Connect…") { if g.hasClient { g.pick() } else { g.chooseClient() } }.disabled(!on)
            Toggle("Google Drive", isOn: $on).toggleStyle(.switch).labelsHidden()
        }
    }
}
struct Panel: View {
    @ObservedObject var h: Helper
    @AppStorage(Helper.macGames) var macOn = true
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text(h.status).font(.headline); Spacer(); Button(h.pairing ? "Pairing…" : h.paired ? "Pair Again" : "Pair My Phone") { h.pair() }.disabled(h.pairing) }
            if let j = h.job {
                VStack(alignment: .leading) {
                    Text(j.state == .installing ? "Installing \(j.name) \(j.version)" : j.state == .done ? "Installed \(j.name) \(j.version)" : "\(j.name) didn't install")
                    if j.state == .installing { if let p = j.percent { ProgressView(value: p, total: 100) } else { ProgressView().progressViewStyle(.linear) } }
                    if let m = j.message { Text(m).font(.caption).foregroundStyle(.secondary) }
                }
            }
            HStack {
                Label(macOn ? "Apps on this Mac" : "Apps on this Mac: off", systemImage: "laptopcomputer").font(.callout).foregroundStyle(macOn ? .primary : .secondary); Spacer()
                Toggle("Apps on this Mac", isOn: $macOn).toggleStyle(.switch).labelsHidden().disabled(h.job?.state == .installing)
            }
            List(macOn ? h.games : []) { g in
                HStack {
                    if let d = g.icon, let i = NSImage(data: d) { Image(nsImage: i).resizable().frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 7)) }
                    VStack(alignment: .leading) { Text("\(g.name) \(g.version)"); Text(g.problem ?? (g.installed.map { "On your phone: \($0)" } ?? "Not on your phone")).font(.caption).foregroundStyle(.secondary) }
                    Spacer(); Text(ByteCountFormatter.string(fromByteCount: Int64(g.fileSize), countStyle: .file)).foregroundStyle(.secondary)
                }
            }
            GoogleRow(g: h.google)
            ForEach(h.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
            HStack { Text(h.folders.map(\.path).joined(separator: "\n")).font(.caption).foregroundStyle(.secondary); Spacer(); Button("Choose Folder…") { h.chooseFolder() }; Button("Refresh") { h.refresh() } }
        }.padding()
    }
}
