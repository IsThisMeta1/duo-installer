import Foundation
import Network

/// What the phone and the Mac say to each other. Every connection is encrypted with a key only these two have.
struct Game: Codable, Identifiable, Hashable {
    var id: String, name: String, bundleID: String, version: String
    var fileSize: UInt64, unpackedSize: UInt64
    var problem: String?          // why it can't be installed, if it can't
    var expires: Date?, icon: Data?
    var installed: String?        // version on the phone now
}
struct Job: Codable, Equatable {
    enum State: String, Codable { case installing, done, failed }
    var id: String, name: String, version: String, state: State, started: Date; var ended: Date? = nil
    var percent: Double?, message: String?
}
struct Ask: Codable { var cmd: String; var id: String? = nil; var offer: Offer? = nil }
/// A game on the drive in the phone, for which the Mac should serve the info file.
struct Offer: Codable { var token: String, bundleID: String, version: String, name: String }
struct Reply: Codable { var mac: String?; var games: [Game]?; var notes: [String]?; var job: Job?; var error: String?; var link: String? = nil; var web: String? = nil; var cloud: CloudPass? = nil }
/// The apps picked in Google Drive and a pass for reading them that Google ends after about an hour.
struct CloudFile: Codable, Hashable { var id: String, name: String, size: UInt64 }
struct CloudPass: Codable { var token: String, files: [CloudFile] }
struct Pairing: Codable { var key: Data; var mac: String }

enum Wire {
    static let service = "_duoinstaller._tcp"
    static func params(_ key: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options(), o = tls.securityProtocolOptions
        let k = key.withUnsafeBytes { DispatchData(bytes: $0) }, n = Data("duo-installer".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(o, k as __DispatchData, n as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(o, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_256_GCM_SHA384))!)
        sec_protocol_options_set_min_tls_protocol_version(o, .TLSv12); sec_protocol_options_set_max_tls_protocol_version(o, .TLSv12)
        let tcp = NWProtocolTCP.Options(); tcp.connectionTimeout = 6; tcp.enableKeepalive = true
        return NWParameters(tls: tls, tcp: tcp)
    }
    static func send<T: Encodable>(_ c: NWConnection, _ v: T, then: @escaping (Error?) -> Void) {
        guard let d = try? JSONEncoder().encode(v) else { return then(NWError.posix(.EINVAL)) }
        var n = UInt32(d.count).bigEndian
        c.send(content: Data(bytes: &n, count: 4) + d, completion: .contentProcessed { then($0) })
    }
    static func receive<T: Decodable>(_ c: NWConnection, _ t: T.Type, limit: Int, done: @escaping (T?) -> Void) {
        c.receive(minimumIncompleteLength: 4, maximumLength: 4) { h, _, _, _ in
            guard let h, h.count == 4 else { return done(nil) }
            let n = Int(h.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard n > 0, n <= limit else { return done(nil) }
            c.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, _ in done(d.flatMap { try? JSONDecoder().decode(T.self, from: $0) }) }
        }
    }
    /// One question, one answer, then the connection closes.
    static func ask(_ to: NWEndpoint, _ key: Data, _ a: Ask, timeout: Double = 10, done: @escaping (Reply?) -> Void) {
        let q = DispatchQueue(label: "ask"), c = NWConnection(to: to, using: params(key)); var over = false
        func end(_ r: Reply?) { if !over { over = true; c.cancel(); done(r) } }
        c.stateUpdateHandler = { s in switch s {
            case .ready: send(c, a) { e in if e != nil { q.async { end(nil) } } }; receive(c, Reply.self, limit: 32 << 20) { r in q.async { end(r) } }
            case .failed: end(nil)
            default: break } }
        c.start(queue: q); q.asyncAfter(deadline: .now() + timeout) { end(nil) }
    }
}
