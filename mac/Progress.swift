import Darwin
import Foundation

/// Apple's tool gives no percentage, so look at how far its service has read through the game file.
enum SendProgress {
    static func position(of path: String) -> UInt64? {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var pids = [pid_t](repeating: 0, count: 8192)
        let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        guard n > 0 else { return nil }
        var best: UInt64?
        for pid in pids.prefix(n) {
            var name = [CChar](repeating: 0, count: 64); proc_name(pid, &name, 64)
            guard String(cString: name).hasPrefix("CoreDeviceServi") else { continue }
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0); guard size > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 16)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
            for f in fds.prefix(max(0, Int(got)) / MemoryLayout<proc_fdinfo>.stride) where f.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var v = vnode_fdinfowithpath()
                guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDVNODEPATHINFO, &v, Int32(MemoryLayout<vnode_fdinfowithpath>.size)) > 0 else { continue }
                let p = withUnsafeBytes(of: v.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                if p == real, v.pfi.fi_offset > 0 { best = max(best ?? 0, UInt64(v.pfi.fi_offset)) }
            }
        }
        return best
    }
}
