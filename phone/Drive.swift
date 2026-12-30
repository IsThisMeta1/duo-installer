import SwiftUI
import UIKit

/// Installs from a drive plugged into this phone: the Mac hands iOS the small info file, this app streams the game.
@MainActor final class Drive: ObservableObject {
    @Published var games: [IPA] = []
    @Published var problems: [String] = []
    @Published var trusted = false
    @Published var scanning = false
    @Published var active: URL?
    @Published var asking = false
    @Published var sent: UInt64 = 0
    @Published var total: UInt64 = 0
    @Published var speed = 0.0
    @Published var folderName: String?
    @Published var message: String?
    private let server = Server(port: Server.phonePort, host: "localhost", local: true)
    private var cert: SecCertificate?, identity: SecIdentity?, folder: URL?, began: Date?, hold = UIBackgroundTaskIdentifier.invalid

    init() {
        server.onError = { t in Task { @MainActor in self.message = t } }
        server.onProgress = { s, t in Task { @MainActor in
            if self.began == nil { self.began = Date() }
            if s > self.sent { self.sent = s }; self.total = t
            let e = -(self.began?.timeIntervalSinceNow ?? 0); if e > 1 { self.speed = Double(self.sent) / e }
            if self.sent >= t, !self.logged { self.logged = true; Server.log("sent all \(t) bytes in \(String(format: "%.1f", e)) s") }
        } }
        do {
            let (i, c) = try Server.identity(p12: Data(contentsOf: Bundle.main.url(forResource: "phone", withExtension: "p12")!), password: "duo")
            identity = i; cert = c; try server.start(identity: i)
        } catch { message = error.localizedDescription }
        check()
        if let b = UserDefaults.standard.data(forKey: "folder") { var stale = false
            if let u = try? URL(resolvingBookmarkData: b, bookmarkDataIsStale: &stale) { open(u) } }
    }
    private var logged = false
    func check() { trusted = cert.map { Server.trusted($0) } ?? false }
    func open(_ u: URL) {
        folder?.stopAccessingSecurityScopedResource()
        guard u.startAccessingSecurityScopedResource() else { folder = nil; folderName = nil; return }
        folder = u; folderName = u.lastPathComponent
        if let b = try? u.bookmarkData() { UserDefaults.standard.set(b, forKey: "folder") }
        scan()
    }
    func scan() {
        guard let folder, !scanning else { return }
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [IPA] = [], bad: [String] = []
            do {
                for u in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) where u.pathExtension.lowercased() == "ipa" {
                    do { found.append(try IPA(url: u)) } catch { bad.append("\(u.lastPathComponent): \(error.localizedDescription)") }
                }
            } catch { bad.append("Plug the drive in, then pull down to refresh.") }
            found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            Task { @MainActor in self.games = found; self.problems = bad; self.scanning = false }
        }
    }
    func install(_ g: IPA, via m: Model) {
        check()
        guard trusted, let identity else { message = "Trust the certificate first."; return }
        guard m.connected else { message = "Open Duo Installer Helper on your Mac first."; return }
        let need = g.fileSize + g.unpackedSize
        guard m.free > need else { message = "Not enough space. To be safe, this needs about \(size(need)) free, and the phone has \(size(m.free))."; return }
        active = g.url; asking = true; sent = 0; total = g.fileSize; speed = 0; began = nil; logged = false
        UIApplication.shared.isIdleTimerDisabled = true
        Server.log("drive install \(g.bundleID) \(g.version)")
        server.ensure(identity: identity) { e in Task { @MainActor in
            if let e { return self.stop("This phone's server didn't start: \(e.localizedDescription)") }
            let token = self.server.offer(g)
            m.offer(Offer(token: token, bundleID: g.bundleID, version: g.version, name: g.name)) { r in
                if let e = r?.error { return self.stop(e) }
                guard let r, let link = r.link.flatMap({ URL(string: $0) }), let web = r.web else { return self.stop("The Mac didn't answer.") }
                Server.ping(web, Server.macPort) { e in Task { @MainActor in if let e { self.stop("This phone can't open the Mac's info file: \(e.localizedDescription)") } else { self.go(link) } } }
            }
        } }
    }
    private func go(_ link: URL) {
        UIApplication.shared.open(link) { ok in Server.log("link opened \(ok)"); self.asking = false; if !ok { self.stop("iOS refused the install link.") } }
    }
    private func stop(_ t: String) { Server.log(t); message = t; finish() }
    func finish() { active = nil; asking = false; UIApplication.shared.isIdleTimerDisabled = false }
    func phase(_ p: ScenePhase) {
        Server.log("phase \(p)")
        if p == .active { check(); endHold(); if folder != nil, active == nil { scan() }; if let identity { server.ensure(identity: identity) { _ in } } }
        if p == .background, active != nil, hold == .invalid { hold = UIApplication.shared.beginBackgroundTask { Server.log("background time ran out"); self.endHold() } }
    }
    private func endHold() { if hold != .invalid { UIApplication.shared.endBackgroundTask(hold); hold = .invalid } }
}

struct DriveSection: View {
    @ObservedObject var d: Drive
    @ObservedObject var m: Model
    @Binding var picking: Bool
    var body: some View {
        Section {
            if !d.trusted {
                Text("Install the Duo Installer profile in Settings › General › VPN & Device Management, then turn it on in Settings › General › About › Certificate Trust Settings.").font(.subheadline)
                Button("Check again") { d.check() }
            } else {
                Button(d.folderName.map { "Folder: \($0)" } ?? "Choose the folder on your drive", systemImage: "externaldrive") { picking = true }
                if d.scanning && d.games.isEmpty { ProgressView() }
                ForEach(d.games) { g in row(g) }
                ForEach(d.problems, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange) }
            }
        } header: { Text("From the drive in this phone") } footer: { if d.trusted { Text("Your Mac sends only a tiny info file. Keep this app open until the app is sent.") } }
            .alert("Duo Installer", isPresented: Binding(get: { d.message != nil }, set: { if !$0 { d.message = nil } })) { Button("OK") {} } message: { Text(d.message ?? "") }
    }
    func row(_ g: IPA) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Group { if let x = g.icon, let i = UIImage(data: x) { Image(uiImage: i).resizable() } else { Image(systemName: "app.dashed").resizable().padding(10).foregroundStyle(.secondary) } }
                    .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    Text(g.name).font(.headline); Text("\(g.version) · \(size(g.fileSize))").font(.subheadline).foregroundStyle(.secondary)
                    if !g.signed || g.expired { Text(g.signed ? "Its signature has expired" : "Not signed yet").font(.caption).foregroundStyle(.orange) }
                }
                Spacer()
                if d.active == g.url { Button("Done") { d.finish() }.buttonStyle(.bordered).buttonBorderShape(.capsule) }
                else { Button("Install") { d.install(g, via: m) }.buttonStyle(.bordered).buttonBorderShape(.capsule).disabled(!g.signed || g.expired || d.active != nil || m.job?.state == .installing) }
            }
            if d.active == g.url {
                ProgressView(value: Double(d.sent), total: Double(max(d.total, 1)))
                Text(d.asking ? "Getting the info file…" : d.sent >= d.total ? "Sent. iOS is installing it now, which takes a few minutes for a big game. The icon may sit near 60%, so leave it alone." : "Sent \(size(d.sent)) of \(size(d.total))" + (d.speed > 0 ? " · \(size(UInt64(d.speed)))/s" : "")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4)
    }
}
