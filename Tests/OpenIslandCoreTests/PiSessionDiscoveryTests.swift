import Foundation
import Testing
@testable import OpenIslandCore

struct PiSessionDiscoveryTests {
    /// Writes a single pi registry entry (`<pid>.json`) into `registryRoot`.
    private func writeRegistryEntry(
        in registryRoot: URL,
        pid: Int,
        sessionId: String,
        cwd: String,
        updatedAt: Date
    ) throws {
        let ms = Int(updatedAt.timeIntervalSince1970 * 1000)
        let object: [String: Any] = [
            "v": 1,
            "pid": pid,
            "ppid": 1,
            "startedAt": ms,
            "updatedAt": ms,
            "sessionId": sessionId,
            "cwd": cwd,
            "capabilities": ["queueing": true, "steering": true],
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: registryRoot.appendingPathComponent("\(pid).json"))
    }

    /// pi never deletes its registry files on exit, so a fresh heartbeat is not
    /// proof of liveness. Only entries whose backing PID is still running may be
    /// reported as live — otherwise the notch fills with phantom "Running"
    /// sessions for processes that died hours ago.
    @Test
    func liveRegistryEntriesIgnoresDeadProcessesWithFreshHeartbeat() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-pi-\(UUID().uuidString)", isDirectory: true)
        let registryRoot = root.appendingPathComponent("registry", isDirectory: true)
        let sessionsRoot = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: registryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let alivePID = Int(ProcessInfo.processInfo.processIdentifier)
        let deadPID = 2_000_000 // far above macOS PID_MAX — guaranteed not running
        let now = Date()

        try writeRegistryEntry(
            in: registryRoot,
            pid: alivePID,
            sessionId: "pi-alive",
            cwd: "/tmp/alive-workspace",
            updatedAt: now
        )
        // Dead process, but heartbeat is just as fresh as the live one.
        try writeRegistryEntry(
            in: registryRoot,
            pid: deadPID,
            sessionId: "pi-dead",
            cwd: "/tmp/dead-workspace",
            updatedAt: now
        )

        let discovery = PiSessionDiscovery(
            registryRootURL: registryRoot,
            sessionsRootURL: sessionsRoot
        )

        let liveIDs = discovery.liveSessionIDs(now: now)
        #expect(liveIDs == ["pi-alive"])

        let records = discovery.discoverRecentSessions(now: now)
        #expect(records.count == 1)
        #expect(records.first?.sessionID == "pi-alive")
        #expect(records.first?.phase == .running)
    }

    @Test
    func isProcessAliveDetectsCurrentProcessAndRejectsBogusPID() {
        let alivePID = Int(ProcessInfo.processInfo.processIdentifier)
        #expect(PiSessionDiscovery.isProcessAlive(alivePID))
        #expect(!PiSessionDiscovery.isProcessAlive(2_000_000))
        #expect(!PiSessionDiscovery.isProcessAlive(0))
        #expect(!PiSessionDiscovery.isProcessAlive(-1))
    }
}
