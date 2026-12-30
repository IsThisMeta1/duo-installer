import AppKit
import CryptoKit
import Network

/// Signs in to Google Drive in the browser and lets the owner pick apps there. Google's `drive.file` permission covers only the picked files.
/// The lasting sign-in stays in this Mac's Application Support folder; the phone only ever gets passes that end after about an hour.
final class Google: ObservableObject {
    struct Client: Codable { var client_id: String, client_secret: String? }
    private struct Saved: Codable { var refresh: String, ids: [String] }
    @Published var text = "Not connected"
    @Published var busy = false
    @Published var connected = false
    @Published var hasClient = false
    private let q = DispatchQueue(label: "google"), dir: URL, scope = "https://www.googleapis.com/auth/drive.file"
    private var client: Client?, saved: Saved?, pass: (String, Date)?, listener: NWListener?
    init(_ d: URL) {
        dir = d
        client = (try? Data(contentsOf: d.appendingPathComponent("google-client"))).flatMap { try? JSONDecoder().decode(Client.self, from: $0) }
        saved = (try? Data(contentsOf: d.appendingPathComponent("google"))).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        hasClient = client != nil; connected = saved != nil
        if let n = saved?.ids.count { text = "\(n) picked" }
    }
    private func write<T: Encodable>(_ v: T, _ name: String) throws {
        let u = dir.appendingPathComponent(name)
        guard try FileManager.default.createFile(atPath: u.path, contents: JSONEncoder().encode(v), attributes: [.posixPermissions: 0o600]) else { throw InstallError("Couldn't save the Google sign-in") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path)
    }
    private func say(_ t: String, busy b: Bool = false) { DispatchQueue.main.async { self.text = t; self.busy = b; self.connected = self.saved != nil; self.hasClient = self.client != nil } }

    /// The file from Google's developer site that says which app is asking.
    func chooseClient() {
        let p = NSOpenPanel(); p.allowedContentTypes = [.json]; p.prompt = "Use This File"; p.message = "Choose the client_secret file you downloaded from Google."
        guard p.runModal() == .OK, let u = p.url else { return }
        do {
            guard let c = try JSONDecoder().decode([String: Client].self, from: Data(contentsOf: u))["installed"] else { throw InstallError("") }
            try write(c, "google-client"); client = c; hasClient = true; pick()
        } catch { say("That isn't a \"Desktop app\" file from Google.") }
    }
    /// Opens Google's own page to sign in and pick apps.
    func pick() { q.async {
        guard let c = self.client else { return }
        func random() -> String { Data((0..<32).map { _ in UInt8.random(in: 0...255) }).url64 }
        let state = random(), verifier = random()
        self.listener?.cancel()
        let p = NWParameters.tcp; p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let l = try? NWListener(using: p) else { return self.say("Couldn't start the sign-in.") }
        self.listener = l
        l.newConnectionHandler = { k in k.start(queue: self.q); self.read(k, Data()) { path in self.back(path, k, l, c, state, verifier) } }
        l.stateUpdateHandler = { s in
            guard case .ready = s, let port = l.port?.rawValue else { return }
            var u = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            u.queryItems = ["client_id": c.client_id, "scope": self.scope, "redirect_uri": "http://127.0.0.1:\(port)", "response_type": "code", "access_type": "offline", "prompt": "consent",
                            "trigger_onepick": "true", "allow_multiple": "true", "state": state, "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).url64, "code_challenge_method": "S256"].map { .init(name: $0.key, value: $0.value) }
            let url = u.url!; DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        }
        l.start(queue: self.q); self.say("Waiting for you in the browser…", busy: true)
        self.q.asyncAfter(deadline: .now() + 900) { if self.listener === l { l.cancel(); self.listener = nil; self.say("The sign-in took too long. Try again.") } }
    } }
    private func read(_ k: NWConnection, _ had: Data, _ done: @escaping (String) -> Void) {
        k.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { d, _, end, e in
            let b = had + (d ?? Data())
            if b.range(of: Data("\r\n\r\n".utf8)) != nil { let r = String(decoding: b, as: UTF8.self).split(separator: " ", maxSplits: 2); if r.count > 1, r[0] == "GET" { done(String(r[1])) } else { k.cancel() } }
            else if end || e != nil || b.count > 65_536 { k.cancel() } else { self.read(k, b, done) }
        }
    }
    private func back(_ path: String, _ k: NWConnection, _ l: NWListener, _ c: Client, _ state: String, _ verifier: String) {   // on q
        func page(_ t: String) {
            let b = "<!doctype html><meta charset=utf-8><title>Duo Installer</title><body style='font:20px -apple-system;margin:80px'>\(t)"
            k.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\nContent-Length: \(b.utf8.count)\r\n\r\n\(b)".utf8), completion: .contentProcessed { _ in k.cancel() })
        }
        let v = Dictionary((URLComponents(string: path)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        guard listener === l, v["state"] == state, let port = l.port?.rawValue else { return page("Nothing to do here.") }
        listener = nil; q.asyncAfter(deadline: .now() + 2) { l.cancel() }
        guard let code = v["code"] else { page("Nothing was connected. You can close this tab."); return say(v["error"].map { "Google said: \($0)" } ?? "Nothing was connected.") }
        let ids = (v["picked_file_ids"] ?? "").split(separator: ",").map(String.init).filter { $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil }
        do {
            let r = try token(["grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": "http://127.0.0.1:\(port)"], c)
            guard let refresh = r["refresh_token"] as? String ?? saved?.refresh else { throw InstallError("Google didn't give a lasting sign-in.") }
            let all = (saved?.ids ?? []) + ids.filter { !(saved?.ids ?? []).contains($0) }, s = Saved(refresh: refresh, ids: all)
            try write(s, "google"); saved = s; keep(r)
            page(ids.isEmpty ? "Connected, but no apps were picked. You can close this tab." : "Done. You can close this tab.")
            let (p, e) = look(); say(e ?? Google.count(p?.files.count ?? 0))
        } catch { page("That didn't work. You can close this tab."); say(error.localizedDescription) }
    }
    static func count(_ n: Int) -> String { n == 0 ? "Connected, no apps picked yet" : n == 1 ? "1 app" : "\(n) apps" }
    private func keep(_ r: [String: Any]) { if let t = r["access_token"] as? String { pass = (t, Date().addingTimeInterval((r["expires_in"] as? Double ?? 3600) - 300)) } }
    private func call(_ r: URLRequest) throws -> (Int, [String: Any]) {
        let s = DispatchSemaphore(value: 0); nonisolated(unsafe) var out: (Int, [String: Any])?, err: Error?
        var r = r; r.timeoutInterval = 15
        URLSession.shared.dataTask(with: r) { d, h, e in
            err = e; if let h = h as? HTTPURLResponse { out = (h.statusCode, d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]) }; s.signal() }.resume()
        s.wait(); if let out { return out }; throw InstallError("Couldn't reach Google: \(err?.localizedDescription ?? "no answer")")
    }
    private func token(_ f: [String: String], _ c: Client) throws -> [String: Any] {
        var r = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!); r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var f = f; f["client_id"] = c.client_id; f["client_secret"] = c.client_secret
        let ok = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        r.httpBody = Data(f.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: ok)!)" }.joined(separator: "&").utf8)
        let (n, j) = try call(r)
        if n == 200 { return j }
        throw InstallError(j["error"] as? String == "invalid_grant" ? "The Google sign-in has ended. Connect again." : "Google refused the sign-in (\(j["error"] as? String ?? "\(n)")).")
    }
    /// For the phone: a pass and the picked apps that are still there. `fresh` skips a pass the phone says no longer works.
    func list(fresh: Bool, _ done: @escaping (CloudPass?, String?) -> Void) { q.async {
        guard self.saved != nil else { return done(nil, nil) }
        if fresh { self.pass = nil }
        let (p, e) = self.look(); if self.listener == nil { self.say(e ?? Google.count(p?.files.count ?? 0)) }
        done(p, e)
    } }
    private func look() -> (CloudPass?, String?) {   // on q
        guard let s = saved, let c = client else { return (nil, "Google Drive isn't connected.") }
        do {
            if pass.map({ $0.1 < Date() }) ?? true { keep(try token(["grant_type": "refresh_token", "refresh_token": s.refresh], c)) }
            guard let t = pass?.0 else { throw InstallError("Google didn't give a pass.") }
            var files: [CloudFile] = []
            for id in s.ids {
                var r = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?fields=id,name,size,trashed&supportsAllDrives=true")!)
                r.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
                let (n, j) = try call(r)
                if n == 404 { continue }
                guard n == 200 else { throw InstallError((j["error"] as? [String: Any])?["message"] as? String ?? "Google Drive isn't answering (\(n)).") }
                guard j["trashed"] as? Bool != true, let name = j["name"] as? String, name.lowercased().hasSuffix(".ipa"), let z = (j["size"] as? String).flatMap(UInt64.init), z > 0 else { continue }
                files.append(CloudFile(id: id, name: name, size: z))
            }
            return (CloudPass(token: t, files: files), nil)
        } catch { return (nil, error.localizedDescription) }
    }
}
extension Data { var url64: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") } }
