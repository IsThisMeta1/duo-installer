import Foundation

/// The pass for reading the picked apps. The Mac gives a new one when Google stops accepting the old one.
final class CloudAccess: @unchecked Sendable {
    private let lock = NSLock(); private var token: String?
    var renew: ((@escaping (String?) -> Void) -> Void)?
    func set(_ t: String?) { lock.lock(); token = t; lock.unlock() }
    func get(not bad: String?, _ done: @escaping (String?) -> Void) {
        lock.lock(); let t = token; lock.unlock()
        if let t, t != bad { return done(t) }
        guard let renew else { return done(nil) }
        renew { n in if let n { self.set(n) }; done(n) }
    }
}

/// Reads one piece of a file in Google Drive, with new tries when the connection drops.
final class Fetch: NSObject, URLSessionDataDelegate {
    nonisolated(unsafe) static var base = "https://www.googleapis.com/drive/v3/files/", pause = 1.0
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.allowsCellularAccess = false          // apps are tens of GB
        c.timeoutIntervalForRequest = 20; c.httpMaximumConnectionsPerHost = 6; c.urlCache = nil
        return URLSession(configuration: c, delegate: nil, delegateQueue: nil)
    }()
    private let file: CloudFile, access: CloudAccess, at: UInt64, count: Int, done: (Result<Data, Error>) -> Void
    private let lock = NSLock()
    private var got = Data(), code = 0, bad: String?, used: String?, tries = 0, over = false, task: URLSessionDataTask?
    init(_ f: CloudFile, _ a: CloudAccess, at: UInt64, count: Int, _ done: @escaping (Result<Data, Error>) -> Void) {
        file = f; access = a; self.at = at; self.count = count; self.done = done
    }
    private func end(_ r: Result<Data, Error>) { lock.lock(); let was = over; over = true; lock.unlock(); if !was { done(r) } }
    func cancel() { lock.lock(); over = true; let t = task; lock.unlock(); t?.cancel() }
    func start() {
        access.get(not: bad) { t in
            guard let t else { return self.again("The Mac didn't give a new pass for Google Drive. Is the helper open?") }
            var r = URLRequest(url: URL(string: Fetch.base + self.file.id + "?alt=media&supportsAllDrives=true")!)
            r.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
            r.setValue("bytes=\(self.at)-\(self.at + UInt64(self.count) - 1)", forHTTPHeaderField: "Range")
            r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.over else { return }
            self.used = t; self.got = Data(); self.got.reserveCapacity(self.count); self.code = 0
            let k = Fetch.session.dataTask(with: r); k.delegate = self; self.task = k; k.resume()
        }
    }
    private func again(_ why: String) {
        lock.lock(); tries += 1; let n = tries, o = over; lock.unlock()
        guard !o else { return }
        guard n < 12 else { return end(.failure(InstallError(why))) }
        DispatchQueue.global().asyncAfter(deadline: .now() + min(10, Double(n) * 2) * Fetch.pause) { self.start() }
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse, completionHandler ok: @escaping (URLSession.ResponseDisposition) -> Void) {
        let h = r as? HTTPURLResponse; code = h?.statusCode ?? 0
        if code == 206, h?.value(forHTTPHeaderField: "Content-Range") != "bytes \(at)-\(at + UInt64(count) - 1)/\(file.size)" { code = -1 }
        ok(code == 200 ? .cancel : .allow)      // 200 would be the whole file
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive d: Data) { if got.count + d.count <= max(count, 1 << 16) { got.append(d) } else { code = -1; dataTask.cancel() } }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        if code == 206, e == nil, got.count == count { return end(.success(got)) }
        let text = String(decoding: got.prefix(4000), as: UTF8.self)
        switch code {
        case -1: end(.failure(InstallError("\(file.name) changed in Google Drive. Pull down to refresh.")))
        case 200: end(.failure(InstallError("Google Drive didn't send the app in pieces.")))
        case 401: bad = used; again("Google Drive didn't accept the sign-in. Connect it again in the helper.")
        case 403 where !text.contains("ateLimitExceeded"):
            end(.failure(InstallError(text.contains("downloadQuotaExceeded") ? "Google's download limit for this file is reached. Try again tomorrow." : "Google Drive refused to send \(file.name).")))
        case 404: end(.failure(InstallError("\(file.name) isn't in Google Drive any more, or it needs to be picked again in the helper.")))
        default: again(e.map { "Lost the connection to Google Drive: \($0.localizedDescription)" } ?? "Google Drive isn't answering (\(code)).")
        }
    }
    /// For the small reads that list a app. Not for the main thread.
    static func now(_ f: CloudFile, _ a: CloudAccess, _ at: UInt64, _ n: Int) throws -> Data {
        guard n > 0 else { return Data() }
        let s = DispatchSemaphore(value: 0); nonisolated(unsafe) var out: Result<Data, Error> = .failure(InstallError("No answer"))
        let k = Fetch(f, a, at: at, count: n) { out = $0; s.signal() }
        k.start(); s.wait(); return try out.get()
    }
}

/// Reads ahead a few pieces at a time and hands them over in order. Only these pieces are in memory; nothing is saved.
final class CloudFeed: Feed, @unchecked Sendable {
    private let q = DispatchQueue(label: "cloud"), file: CloudFile, access: CloudAccess, end: UInt64
    private let piece: UInt64 = 4 << 20, ahead = 6
    private var ask: UInt64, give: UInt64, ready: [UInt64: Data] = [:], running: [UInt64: Fetch] = [:], waiting: ((Result<Data, Error>) -> Void)?, failed: Error?, closed = false
    init(_ f: CloudFile, _ a: CloudAccess, _ from: UInt64, _ to: UInt64) { file = f; access = a; ask = from; give = from; end = to }
    func next(_ done: @escaping (Result<Data, Error>) -> Void) { q.async { self.waiting = done; self.step() } }
    func close() { q.async { self.closed = true; self.running.values.forEach { $0.cancel() }; self.running = [:]; self.ready = [:]; self.waiting = nil } }
    private func step() {
        guard !closed else { return }
        if let w = waiting {
            if let d = ready.removeValue(forKey: give) { give += UInt64(d.count); waiting = nil; w(.success(d)) }
            else if let failed { waiting = nil; return w(.failure(failed)) }
        }
        while failed == nil, ask < end, ready.count + running.count < ahead {
            let at = ask, n = min(piece, end - at); ask += n
            let k = Fetch(file, access, at: at, count: Int(n)) { r in self.q.async {
                self.running[at] = nil
                switch r { case .success(let d): self.ready[at] = d; case .failure(let e): self.failed = self.failed ?? e }
                self.step()
            } }
            running[at] = k; k.start()
        }
    }
}
