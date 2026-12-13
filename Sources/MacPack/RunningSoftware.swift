import AppKit
import Darwin
import Foundation
import MacPackShared

/// Finds the running software that plug-in installers commonly refuse to run
/// alongside. Scans every process (like the packages' own `ps -axo comm`
/// checks) rather than only Dock apps, so helper-launched hosts are seen too.
enum RunningSoftware {
    struct Match: Hashable {
        let pid: pid_t
        let executableName: String
        let displayName: String
        let ownedByCurrentUser: Bool
    }

    struct Snapshot {
        let audioHosts: [Match]
        let auHostingServices: [Match]

        var hostNames: [String] {
            var seen = Set<String>()
            return audioHosts.map(\.displayName).filter { seen.insert($0).inserted }
        }
    }

    static func scan() -> Snapshot {
        var hosts: [Match] = []
        var services: [Match] = []
        let ownUID = getuid()

        for pid in allPIDs() where pid > 0 {
            guard let path = executablePath(of: pid) else { continue }
            let name = (path as NSString).lastPathComponent
            let isHost = AudioHostCatalog.isAudioHost(executableName: name)
            let isService = AudioHostCatalog.isAUHostingService(executableName: name)
            guard isHost || isService else { continue }

            let process = Match(
                pid: pid,
                executableName: name,
                displayName: displayName(executablePath: path, fallback: name),
                ownedByCurrentUser: owner(of: pid) == ownUID
            )
            if isHost { hosts.append(process) } else { services.append(process) }
        }
        return Snapshot(audioHosts: hosts, auHostingServices: services)
    }

    /// Asks lingering AU hosting services to exit. Only called when no audio
    /// host is running, so nothing is using them; they relaunch on demand.
    @discardableResult
    static func terminateIdleAUHostingServices(in snapshot: Snapshot) -> Int {
        guard snapshot.audioHosts.isEmpty else { return 0 }
        var signalled = 0
        for service in snapshot.auHostingServices where service.ownedByCurrentUser {
            if kill(service.pid, SIGTERM) == 0 {
                signalled += 1
                NSLog("MacPack: asked idle %@ (pid %d) to exit so a blocked package can install", service.executableName, service.pid)
            }
        }
        return signalled
    }

    /// The enclosing app bundle's name on disk ("Ableton Live 12 Suite"),
    /// which is what the user sees in Finder. Runtime names can be renamed
    /// by patches or helpers, and bare executables are often just "Live".
    private static func displayName(executablePath: String, fallback: String) -> String {
        var url = URL(fileURLWithPath: executablePath)
        while url.path != "/" {
            url.deleteLastPathComponent()
            if url.pathExtension == "app" {
                return url.deletingPathExtension().lastPathComponent
            }
        }
        return fallback
    }

    private static func allPIDs() -> [pid_t] {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimated) + 64)
        let count = pids.withUnsafeMutableBytes {
            proc_listallpids($0.baseAddress, Int32($0.count))
        }
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count)))
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func owner(of pid: pid_t) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        return info.pbi_uid
    }
}
