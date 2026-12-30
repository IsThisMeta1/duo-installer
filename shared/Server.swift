import Foundation
import Network
import Security

/// Where an app's bytes come from, in order. `next` is called again only after it answered.
protocol Feed: AnyObject { func next(_ done: @escaping (Result<Data, Error>) -> Void); func close() }
final class FileFeed: Feed {
    private let f: FileHandle; private var left: UInt64
    init(_ u: URL, _ a: UInt64, _ b: UInt64) throws { f = try FileHandle(forReadingFrom: u); try f.seek(toOffset: a); left = b - a }
    func next(_ done: @escaping (Result<Data, Error>) -> Void) {
        guard let d = autoreleasepool(invoking: { try? f.read(upToCount: Int(min(left, 1 << 20))) }), !d.isEmpty else { return done(.failure(InstallError("The drive stopped responding."))) }
        left -= UInt64(d.count); done(.success(d))
    }
    func close() { try? f.close() }
}

/// A tiny HTTPS server. On the phone it is reachable only from the phone and streams one IPA from the drive.
/// On the Mac it only hands out the small info file (manifest) iOS wants from another machine.
final class Server {
    static let phonePort: UInt16 = 48443, macPort: UInt16 = 48444
    let port: UInt16, host: String, local: Bool
    init(port: UInt16, host: String, local: Bool) { self.port = port; self.host = host; self.local = local }
    private let q = DispatchQueue(label: "server", attributes: .concurrent)
    private let lock = NSLock()
    private var listener: NWListener?
    private var token = "", ipa: IPA?, manifest: Data?
    var onProgress: ((UInt64, UInt64) -> Void)?      // furthest byte sent, total
    var onError: ((String) -> Void)?

    static func identity(p12: Data, password: String) throws -> (SecIdentity, SecCertificate) {
        var items: CFArray?
        var opts: [String: Any] = [kSecImportExportPassphrase as String: password]
        #if os(macOS)
        opts[kSecImportToMemoryOnly as String] = true
        #endif
        let s = SecPKCS12Import(p12 as CFData, opts as CFDictionary, &items)
        guard s == errSecSuccess, let d = (items as? [[String: Any]])?.first, let any = d[kSecImportItemIdentity as String] else { throw InstallError("Certificate problem (\(s))") }
        let id = any as! SecIdentity
        var cert: SecCertificate?; SecIdentityCopyCertificate(id, &cert)
        guard let cert else { throw InstallError("Certificate problem") }
        return (id, cert)
    }
    /// True once the owner has trusted the private certificate in Settings.
    static func trusted(_ cert: SecCertificate, host: String = "localhost") -> Bool {
        var t: SecTrust?
        SecTrustCreateWithCertificates(cert, SecPolicyCreateSSL(true, host as CFString), &t)
        guard let t else { return false }
        SecTrustSetNetworkFetchAllowed(t, false)
        return SecTrustEvaluateWithError(t, nil)
    }

    /// Small text log in Documents, so a failed install can be explained afterwards.
    private static let logQ = DispatchQueue(label: "log")
    #if os(macOS)
    static let logURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Duo Installer Helper/web.log")
    #else
    static let logURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/log.txt")
    #endif
    static func log(_ t: String) {
        let line = "\(Date().ISO8601Format()) \(t)\n"
        logQ.async {
            if let h = try? FileHandle(forWritingTo: logURL) { _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(line.utf8)); try? h.close() }
            else { try? Data(line.utf8).write(to: logURL) }
        }
    }
    /// Asks our own server a question the way iOS will: same address, same certificate check.
    static func ping(_ host: String, _ port: UInt16, _ done: @escaping (Error?) -> Void) {
        let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 4
        let s = URLSession(configuration: cfg)
        s.dataTask(with: URL(string: "https://\(host):\(port)/ping")!) { _, r, e in
            log("\(port) " + (e.map { "ping failed: \($0 as NSError)" } ?? "ping ok \((r as? HTTPURLResponse)?.statusCode ?? 0)")); done(e)
        }.resume()
        s.finishTasksAndInvalidate()
    }
    /// iOS closes the listening socket while the app is suspended, so check it and restart it when needed.
    func ensure(identity: SecIdentity, tries: Int = 3, _ done: @escaping (Error?) -> Void) {
        Server.ping(host, port) { e in
            guard let e else { return done(nil) }
            guard tries > 0, (e as NSError).code != NSURLErrorServerCertificateUntrusted else { return done(e) }   // a restart can't fix trust
            self.q.async(flags: .barrier) {
                Server.log("restarting server"); self.stop()
                do { try self.start(identity: identity) } catch { Server.log("start failed: \(error)") }
                self.q.asyncAfter(deadline: .now() + 0.5) { self.ensure(identity: identity, tries: tries - 1, done) }
            }
        }
    }

    func start(identity: SecIdentity) throws {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(identity)!)
        let p = NWParameters(tls: tls, tcp: .init())
        p.allowLocalEndpointReuse = true
        if local { p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!) }
        let l = try local ? NWListener(using: p) : NWListener(using: p, on: .init(rawValue: port)!)
        l.newConnectionHandler = { [weak self] c in guard let self else { return }
            c.stateUpdateHandler = { st in if case .failed(let e) = st { Server.log("connection failed: \(e)") } }
            c.start(queue: self.q); self.receive(c, Data()) }
        l.stateUpdateHandler = { s in Server.log("listener \(s)") }
        l.start(queue: q); listener = l
    }
    func stop() { listener?.cancel(); listener = nil }

    /// Phone: offers one IPA under a secret address and returns the secret.
    func offer(_ i: IPA) -> String { lock.lock(); defer { lock.unlock() }; token = UUID().uuidString; ipa = i; return token }
    /// Mac: offers the info file for that IPA and returns the link that makes iOS ask "Install?".
    func offerManifest(token t: String, bundleID: String, version: String, name: String) -> String {
        let m: [String: Any] = ["items": [["assets": [["kind": "software-package", "url": "https://localhost:\(Server.phonePort)/\(t)/app.ipa"]],
            "metadata": ["bundle-identifier": bundleID, "bundle-version": version, "kind": "software", "title": name]]]]
        lock.lock(); defer { lock.unlock() }
        token = t; manifest = try? PropertyListSerialization.data(fromPropertyList: m, format: .xml, options: 0)
        return "itms-services://?action=download-manifest&url=https://\(host):\(port)/\(t)/manifest.plist"
    }

    private func receive(_ c: NWConnection, _ had: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] d, _, done, err in
            guard let self else { return }
            var buf = had; if let d { buf.append(d) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.answer(c, String(decoding: buf[..<end.lowerBound], as: UTF8.self), rest: Data(buf[end.upperBound...]))
            } else if done || err != nil || buf.count > 65_536 { c.cancel() } else { self.receive(c, buf) }
        }
    }
    private func answer(_ c: NWConnection, _ head: String, rest: Data) {
        let lines = head.components(separatedBy: "\r\n"), req = lines[0].split(separator: " ")
        lock.lock(); let tok = token, ipa = self.ipa, manifest = self.manifest; lock.unlock()
        guard req.count >= 2, req[0] == "GET" || req[0] == "HEAD" else { return simple(c, "405 Method Not Allowed", rest: rest) }
        let headOnly = req[0] == "HEAD"
        if req[1] == "/ping" { return simple(c, "200 OK", body: Data("ok".utf8), headOnly: headOnly, rest: rest) }
        Server.log("\(req[0]) \(req[1].split(separator: "/").last ?? "") \(lines.dropFirst().filter { $0.lowercased().hasPrefix("range:") || $0.lowercased().hasPrefix("user-agent:") }.joined(separator: " "))")
        if !tok.isEmpty, let manifest, req[1] == "/\(tok)/manifest.plist" { return simple(c, "200 OK", type: "text/xml", body: manifest, headOnly: headOnly, rest: rest) }
        guard let ipa, !tok.isEmpty else { return simple(c, "404 Not Found", rest: rest) }
        guard req[1] == "/\(tok)/app.ipa" else { return simple(c, "404 Not Found", rest: rest) }
        let total = ipa.fileSize
        var a: UInt64 = 0, b = total, status = "200 OK", extra = ""
        if let r = lines.dropFirst().first(where: { $0.lowercased().hasPrefix("range:") })?.split(separator: "=").last?.split(separator: ",").first {
            let p = r.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
            if p.count == 2 {
                if p[0].isEmpty, let n = UInt64(p[1]) { a = total - min(n, total) }
                else if let s = UInt64(p[0]) { a = s; if let e = UInt64(p[1]), e < total { b = e + 1 } }
                guard a < b else { return simple(c, "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(total)\r\n", rest: rest) }
                status = "206 Partial Content"; extra = "Content-Range: bytes \(a)-\(b - 1)/\(total)\r\n"
            }
        }
        let h = "HTTP/1.1 \(status)\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\n\(extra)Content-Length: \(b - a)\r\n\r\n"
        guard !headOnly else { return send(c, Data(h.utf8)) { self.receive(c, rest) } }
        do {
            let f = try ipa.open?(a, b) ?? FileFeed(ipa.url, a, b)
            send(c, Data(h.utf8)) { self.stream(c, f, at: a, end: b, total: total, rest: rest) }
        } catch { onError?("Can't read the IPA. Is the drive still plugged in?"); c.cancel() }
    }
    private func stream(_ c: NWConnection, _ f: Feed, at: UInt64, end: UInt64, total: UInt64, rest: Data) {
        guard at < end else { f.close(); return receive(c, rest) }
        f.next { [weak self] r in
            guard let self else { return f.close() }
            guard case .success(let d) = r else {
                if case .failure(let e) = r { Server.log("stopped at \(at): \(e.localizedDescription)"); self.onError?(e.localizedDescription) }
                f.close(); return c.cancel()
            }
            c.send(content: d, completion: .contentProcessed { e in
                guard e == nil else { f.close(); return c.cancel() }
                self.onProgress?(at + UInt64(d.count), total)
                self.stream(c, f, at: at + UInt64(d.count), end: end, total: total, rest: rest)
            })
        }
    }
    private func simple(_ c: NWConnection, _ status: String, type: String = "text/plain", extra: String = "", body: Data = Data(), headOnly: Bool = false, rest: Data) {
        let h = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\n\(extra)Content-Length: \(body.count)\r\n\r\n"
        send(c, Data(h.utf8) + (headOnly ? Data() : body)) { self.receive(c, rest) }
    }
    private func send(_ c: NWConnection, _ d: Data, then: @escaping () -> Void) {
        c.send(content: d, completion: .contentProcessed { e in if e == nil { then() } else { c.cancel() } })
    }
}
