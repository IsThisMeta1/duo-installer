import Compression
import Foundation

struct InstallError: LocalizedError { let text: String; init(_ t: String) { text = t }; var errorDescription: String? { text } }

/// Reads the few facts the installer needs from an IPA, without unpacking it.
struct IPA: Identifiable {
    struct Entry { let name: String; let method: Int; let packed: UInt64; let size: UInt64; let offset: UInt64 }
    let url: URL
    let fileSize: UInt64
    let unpackedSize: UInt64
    let name: String, bundleID: String, version: String
    let signed: Bool
    let expires: Date?
    let icon: Data?
    var open: ((UInt64, UInt64) throws -> Feed)?      // set when the app isn't a file on this device
    typealias Reader = (UInt64, Int) throws -> Data
    var id: URL { url }
    var expired: Bool { expires.map { $0 < Date() } ?? false }

    init(url: URL) throws {
        let f = try FileHandle(forReadingFrom: url); defer { try? f.close() }
        try self.init(url: url, total: f.seekToEnd()) { at, n in try f.seek(toOffset: at); return try f.read(upToCount: n) ?? Data() }
    }
    init(url: URL, total: UInt64, _ f: Reader) throws {
        let entries = try IPA.directory(f, total)
        func isTop(_ n: String, _ tail: String) -> Bool {
            let p = n.split(separator: "/", omittingEmptySubsequences: false)
            return p.count >= 3 && p[0] == "Payload" && p[1].hasSuffix(".app") && p.dropFirst(2).joined(separator: "/") == tail
        }
        guard let info = entries.first(where: { isTop($0.name, "Info.plist") }) else { throw InstallError("Not an app IPA") }
        guard let plist = try PropertyListSerialization.propertyList(from: IPA.read(f, info), format: nil) as? [String: Any],
              let bid = plist["CFBundleIdentifier"] as? String else { throw InstallError("Unreadable Info.plist") }
        self.url = url; fileSize = total; unpackedSize = entries.reduce(0) { $0 &+ $1.size }
        bundleID = bid
        name = plist["CFBundleDisplayName"] as? String ?? plist["CFBundleName"] as? String ?? bid
        version = plist["CFBundleShortVersionString"] as? String ?? plist["CFBundleVersion"] as? String ?? "1.0"
        var date: Date?, matches = false
        if let e = entries.first(where: { isTop($0.name, "embedded.mobileprovision") }) {
            let d = try IPA.read(f, e)
            if let a = d.range(of: Data("<?xml".utf8)), let b = d.range(of: Data("</plist>".utf8), in: a.lowerBound..<d.endIndex),
               let p = try? PropertyListSerialization.propertyList(from: d.subdata(in: a.lowerBound..<b.upperBound), format: nil) as? [String: Any] {
                date = p["ExpirationDate"] as? Date
                let app = ((p["Entitlements"] as? [String: Any])?["application-identifier"] as? String ?? "").split(separator: ".").dropFirst().joined(separator: ".")
                matches = app == bid || (app.hasSuffix("*") && bid.hasPrefix(app.dropLast()))
            }
        }
        expires = date
        icon = try? entries.first(where: { isTop($0.name, "AppIcon60x60@2x.png") }).map { try IPA.read(f, $0) }
        signed = matches && entries.contains { isTop($0.name, "_CodeSignature/CodeResources") }
    }

    private static func bytes(_ f: Reader, _ at: UInt64, _ n: Int) throws -> [UInt8] {
        let d = try f(at, n)
        guard d.count == n else { throw InstallError("Damaged IPA") }
        return [UInt8](d)
    }
    private static func le(_ b: [UInt8], _ at: Int, _ n: Int) throws -> UInt64 {
        guard at >= 0, at + n <= b.count else { throw InstallError("Damaged IPA") }
        return (0..<n).reduce(0) { $0 | UInt64(b[at + $1]) << UInt64(8 * $1) }
    }
    private static func directory(_ f: Reader, _ total: UInt64) throws -> [Entry] {
        let n = Int(min(total, 65_557)), tailAt = total - UInt64(n), tail = try bytes(f, tailAt, n)
        guard n >= 22, let e = stride(from: n - 22, through: 0, by: -1).first(where: { tail[$0] == 0x50 && tail[$0 + 1] == 0x4b && tail[$0 + 2] == 5 && tail[$0 + 3] == 6 })
        else { throw InstallError("Not a finished IPA") }
        var count = try le(tail, e + 10, 2), size = try le(tail, e + 12, 4), off = try le(tail, e + 16, 4)
        if count == 0xffff || size == 0xffff_ffff || off == 0xffff_ffff, tailAt + UInt64(e) >= 20 {
            let loc = try bytes(f, tailAt + UInt64(e) - 20, 20)
            guard try le(loc, 0, 4) == 0x0706_4b50 else { throw InstallError("Damaged IPA") }
            let z = try bytes(f, le(loc, 8, 8), 56)
            count = try le(z, 32, 8); size = try le(z, 40, 8); off = try le(z, 48, 8)
        }
        guard size < 256 << 20, off <= total, size <= total - off else { throw InstallError("Damaged IPA") }
        let c = try bytes(f, off, Int(size))
        var out: [Entry] = [], p = 0
        for _ in 0..<count {
            guard try le(c, p, 4) == 0x0201_4b50 else { throw InstallError("Damaged IPA") }
            let nl = Int(try le(c, p + 28, 2)), xl = Int(try le(c, p + 30, 2)), cl = Int(try le(c, p + 32, 2))
            var packed = try le(c, p + 20, 4), full = try le(c, p + 24, 4), at = try le(c, p + 42, 4)
            guard p + 46 + nl + xl + cl <= c.count else { throw InstallError("Damaged IPA") }
            var x = p + 46 + nl; let xe = x + xl
            while x + 4 <= xe {
                let id = try le(c, x, 2), len = Int(try le(c, x + 2, 2)); var q = x + 4
                if id == 1 {
                    if full == 0xffff_ffff { full = try le(c, q, 8); q += 8 }
                    if packed == 0xffff_ffff { packed = try le(c, q, 8); q += 8 }
                    if at == 0xffff_ffff { at = try le(c, q, 8) }
                }
                x += 4 + len
            }
            out.append(Entry(name: String(decoding: c[(p + 46)..<(p + 46 + nl)], as: UTF8.self), method: Int(try le(c, p + 10, 2)), packed: packed, size: full, offset: at))
            p += 46 + nl + xl + cl
        }
        return out
    }
    private static func read(_ f: Reader, _ e: Entry) throws -> Data {
        guard e.size < 16 << 20, e.packed < 16 << 20 else { throw InstallError("Damaged IPA") }
        let h = try bytes(f, e.offset, 30)
        let raw = try bytes(f, e.offset + 30 + le(h, 26, 2) + le(h, 28, 2), Int(e.packed))
        if e.method == 0 { return Data(raw) }
        guard e.method == 8 else { throw InstallError("Unknown compression in IPA") }
        var out = [UInt8](repeating: 0, count: Int(e.size) + 1)
        let n = compression_decode_buffer(&out, out.count, raw, raw.count, nil, COMPRESSION_ZLIB)
        guard n == Int(e.size) else { throw InstallError("Damaged IPA") }
        return Data(out[0..<n])
    }
}
