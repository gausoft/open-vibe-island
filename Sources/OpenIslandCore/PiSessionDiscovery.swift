import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Discovers local `pi` agent sessions, mirroring `CodexRolloutDiscovery` /
/// `ClaudeTranscriptDiscovery` but driven by pi's live process registry.
///
/// pi writes two kinds of files:
///  - a live process registry entry at
///    `~/.pi/agent/statusbridge/registry/<pid>.json` for every running pi
///    process (the canonical liveness signal), and
///  - a JSONL transcript at
///    `~/.pi/agent/sessions/<encoded-cwd>/<ppid>-<nanos>.jsonl`.
///
/// Discovery enumerates the registry (live sessions), locates each session's
/// transcript by matching the registry `sessionId` to the transcript's first
/// `session` line `id`, streams it line-by-line to extract recent activity,
/// and returns ready-to-merge `AgentSession` objects tagged `.pi`.
public final class PiSessionDiscovery: @unchecked Sendable {
    /// A parsed live process registry entry.
    public struct LiveRegistryEntry: Equatable, Sendable {
        public var pid: Int
        public var ppid: Int
        public var sessionId: String
        public var cwd: String
        public var startedAt: Date
        public var updatedAt: Date
    }

    private struct TranscriptSnapshot {
        var sessionID: String?
        var cwd: String?
        var updatedAt: Date?
        var initialUserPrompt: String?
        var lastUserPrompt: String?
        var lastAssistantMessage: String?
        var currentTool: String?
        var currentToolInputPreview: String?
        var model: String?
    }

    private let registryRootURL: URL
    private let sessionsRootURL: URL
    private let fileManager: FileManager
    private let maxAge: TimeInterval

    public static var defaultRegistryRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/statusbridge/registry", isDirectory: true)
    }

    public static var defaultSessionsRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/sessions", isDirectory: true)
    }

    public init(
        registryRootURL: URL = PiSessionDiscovery.defaultRegistryRootURL,
        sessionsRootURL: URL = PiSessionDiscovery.defaultSessionsRootURL,
        fileManager: FileManager = .default,
        maxAge: TimeInterval = 86_400
    ) {
        self.registryRootURL = registryRootURL
        self.sessionsRootURL = sessionsRootURL
        self.fileManager = fileManager
        self.maxAge = maxAge
    }

    /// Reads and parses every live process registry entry. Each file present
    /// here corresponds to a running pi process.
    public func liveRegistryEntries(now: Date = .now) -> [LiveRegistryEntry] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: registryRootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        // pi does not remove its registry file when a process exits, so the
        // directory accumulates stale entries (hundreds, in practice). A recent
        // heartbeat alone is therefore NOT proof of liveness — the backing PID
        // must still be running. We gate on real process liveness and keep the
        // heartbeat window only as a coarse guard against PID reuse on very old
        // entries.
        let cutoff = now.addingTimeInterval(-maxAge)
        var entries: [LiveRegistryEntry] = []
        for fileURL in contents where fileURL.pathExtension == "json" {
            guard let entry = parseRegistryEntry(at: fileURL) else { continue }
            guard entry.updatedAt >= cutoff else { continue }
            guard Self.isProcessAlive(entry.pid) else { continue }
            entries.append(entry)
        }
        return entries
    }

    /// Whether `pid` corresponds to a process that is currently running.
    /// `kill(pid, 0)` performs no signal delivery: it returns `0` when the
    /// process exists and is signalable, and fails with `EPERM` when it exists
    /// but is owned by another user (still alive). `ESRCH` means no such process.
    static func isProcessAlive(_ pid: Int) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid_t(pid), 0) == 0 { return true }
        return errno == EPERM
    }

    /// The set of sessionIDs that currently have a live registry entry. Used by
    /// the process-monitoring coordinator to keep pi sessions alive.
    public func liveSessionIDs(now: Date = .now) -> Set<String> {
        Set(liveRegistryEntries(now: now).map(\.sessionId))
    }

    public func discoverRecentSessions(now: Date = .now) -> [PiTrackedSessionRecord] {
        let entries = liveRegistryEntries(now: now)
        guard !entries.isEmpty else { return [] }

        // Most recent heartbeat wins when the same sessionId appears twice.
        var bySession: [String: LiveRegistryEntry] = [:]
        for entry in entries {
            if let existing = bySession[entry.sessionId], existing.updatedAt >= entry.updatedAt {
                continue
            }
            bySession[entry.sessionId] = entry
        }

        var records: [PiTrackedSessionRecord] = []
        for entry in bySession.values {
            guard let record = makeRecord(for: entry) else { continue }
            records.append(record)
        }

        return records.sorted { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt {
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    // MARK: - Record construction

    private func makeRecord(for entry: LiveRegistryEntry) -> PiTrackedSessionRecord? {
        let workspaceName = WorkspaceNameResolver.workspaceName(for: entry.cwd)
        let transcriptURL = locateTranscript(for: entry)
        let snapshot = transcriptURL.flatMap { streamTranscript(at: $0) }

        let metadata = PiSessionMetadata(
            transcriptPath: transcriptURL?.path,
            initialUserPrompt: snapshot?.initialUserPrompt,
            lastUserPrompt: snapshot?.lastUserPrompt,
            lastAssistantMessage: snapshot?.lastAssistantMessage,
            currentTool: snapshot?.currentTool,
            currentToolInputPreview: snapshot?.currentToolInputPreview,
            model: snapshot?.model,
            sessionId: entry.sessionId
        )

        let summary = snapshot?.lastAssistantMessage
            ?? snapshot?.lastUserPrompt
            ?? "Started pi session in \(workspaceName)."

        // A live registry entry means the process is running.
        let updatedAt = max(entry.updatedAt, snapshot?.updatedAt ?? entry.updatedAt)

        return PiTrackedSessionRecord(
            sessionID: entry.sessionId,
            title: "pi · \(workspaceName)",
            origin: .live,
            attachmentState: .stale,
            summary: summary,
            phase: .running,
            updatedAt: updatedAt,
            jumpTarget: JumpTarget(
                terminalApp: "Unknown",
                workspaceName: workspaceName,
                paneTitle: "pi \(entry.sessionId.prefix(8))",
                workingDirectory: entry.cwd
            ),
            piMetadata: metadata.isEmpty ? nil : metadata
        )
    }

    // MARK: - Registry parsing

    private func parseRegistryEntry(at fileURL: URL) -> LiveRegistryEntry? {
        guard let data = try? Data(contentsOf: fileURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        guard let sessionId = object["sessionId"] as? String, !sessionId.isEmpty,
              let cwd = object["cwd"] as? String, !cwd.isEmpty else {
            return nil
        }

        let pid = intValue(object["pid"]) ?? 0
        let ppid = intValue(object["ppid"]) ?? 0
        let startedAt = msEpochDate(object["startedAt"]) ?? .now
        let updatedAt = msEpochDate(object["updatedAt"]) ?? startedAt

        return LiveRegistryEntry(
            pid: pid,
            ppid: ppid,
            sessionId: sessionId,
            cwd: cwd,
            startedAt: startedAt,
            updatedAt: updatedAt
        )
    }

    // MARK: - Transcript location

    /// Finds the transcript whose first `session` line `id` matches the
    /// registry `sessionId`. Falls back to the `<ppid>-...jsonl` filename
    /// prefix when the cwd encoding directory is present.
    private func locateTranscript(for entry: LiveRegistryEntry) -> URL? {
        let encodedDir = sessionsRootURL.appendingPathComponent(
            Self.encodeCwd(entry.cwd),
            isDirectory: true
        )

        guard let files = try? fileManager.contentsOfDirectory(
            at: encodedDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let jsonlFiles = files
            .filter { $0.pathExtension == "jsonl" }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return lhsDate > rhsDate
            }

        // Prefer a transcript whose session line id matches; otherwise fall
        // back to the ppid-prefixed filename, then the freshest file.
        let ppidPrefix = "\(entry.ppid)-"
        var ppidMatch: URL?
        for fileURL in jsonlFiles {
            if fileURL.lastPathComponent.hasPrefix(ppidPrefix), ppidMatch == nil {
                ppidMatch = fileURL
            }
            if firstSessionLineID(in: fileURL) == entry.sessionId {
                return fileURL
            }
        }

        return ppidMatch ?? jsonlFiles.first
    }

    private func firstSessionLineID(in fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }

        // The session line is always the first line; one chunk is plenty.
        guard let chunk = try? handle.read(upToCount: Self.streamingChunkSize),
              !chunk.isEmpty else {
            return nil
        }

        var buffer = chunk
        for line in extractCompleteLines(from: &buffer) {
            guard let object = jsonObject(for: line) else { continue }
            if object["type"] as? String == "session" {
                return object["id"] as? String
            }
            // First non-session line: stop scanning, no session header.
            return nil
        }
        return nil
    }

    // MARK: - Transcript streaming

    private func streamTranscript(at fileURL: URL) -> TranscriptSnapshot? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }

        var snapshot = TranscriptSnapshot()
        var buffer = Data()

        while let chunk = try? handle.read(upToCount: Self.streamingChunkSize),
              !chunk.isEmpty {
            buffer.append(chunk)
            for line in extractCompleteLines(from: &buffer) {
                apply(line: line, to: &snapshot)
            }
        }

        if !buffer.isEmpty {
            let trailing = String(decoding: buffer, as: UTF8.self)
            if !trailing.isEmpty {
                apply(line: trailing, to: &snapshot)
            }
        }

        return snapshot
    }

    private func apply(line: String, to snapshot: inout TranscriptSnapshot) {
        guard let object = jsonObject(for: line) else { return }

        switch object["type"] as? String {
        case "session":
            if let id = object["id"] as? String, !id.isEmpty {
                snapshot.sessionID = id
            }
            if let cwd = object["cwd"] as? String, !cwd.isEmpty {
                snapshot.cwd = cwd
            }
            updateTimestamp(object["timestamp"], in: &snapshot)

        case "model_change":
            if let modelId = object["modelId"] as? String, !modelId.isEmpty {
                snapshot.model = modelId
            }
            updateTimestamp(object["timestamp"], in: &snapshot)

        case "message":
            updateTimestamp(object["timestamp"], in: &snapshot)
            applyMessage(object["message"] as? [String: Any], to: &snapshot)

        default:
            break
        }
    }

    private func applyMessage(_ message: [String: Any]?, to snapshot: inout TranscriptSnapshot) {
        guard let message,
              let role = message["role"] as? String,
              let parts = message["content"] as? [[String: Any]] else {
            return
        }

        if role == "user" {
            if let text = textPart(in: parts) {
                if snapshot.initialUserPrompt == nil {
                    snapshot.initialUserPrompt = text
                }
                snapshot.lastUserPrompt = text
            }
        } else if role == "assistant" {
            if let text = textPart(in: parts) {
                snapshot.lastAssistantMessage = text
            }
            // The last tool call in the assistant turn is the "current" tool.
            for part in parts where part["type"] as? String == "toolCall" {
                if let name = part["name"] as? String, !name.isEmpty {
                    snapshot.currentTool = name
                    snapshot.currentToolInputPreview = toolPreview(from: part["arguments"])
                }
            }
        }
    }

    private func textPart(in parts: [[String: Any]]) -> String? {
        for part in parts where part["type"] as? String == "text" {
            if let text = part["text"] as? String, let normalized = normalizedText(text) {
                return normalized
            }
        }
        return nil
    }

    private func toolPreview(from arguments: Any?) -> String? {
        if let text = arguments as? String {
            return normalizedText(text)
        }
        guard let arguments,
              JSONSerialization.isValidJSONObject(arguments),
              let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return normalizedText(text)
    }

    private func updateTimestamp(_ value: Any?, in snapshot: inout TranscriptSnapshot) {
        guard let text = value as? String,
              let date = ISO8601DateFormatter().date(from: text) else {
            return
        }
        snapshot.updatedAt = date
    }

    // MARK: - Helpers

    static let streamingChunkSize = 64 * 1_024

    /// Encodes an absolute cwd to pi's session directory name:
    /// drop the leading `/`, replace every `/` with `-`, wrap in `--`…`--`.
    static func encodeCwd(_ cwd: String) -> String {
        var path = cwd
        if path.hasPrefix("/") {
            path.removeFirst()
        }
        let replaced = path.replacingOccurrences(of: "/", with: "-")
        return "--\(replaced)--"
    }

    private func jsonObject(for line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private func extractCompleteLines(from buffer: inout Data) -> [String] {
        let newline = UInt8(ascii: "\n")
        var lines: [String] = []
        while let newlineIndex = buffer.firstIndex(of: newline) {
            let lineData = buffer.prefix(upTo: newlineIndex)
            buffer.removeSubrange(...newlineIndex)
            guard !lineData.isEmpty else { continue }
            lines.append(String(decoding: lineData, as: UTF8.self))
        }
        return lines
    }

    private func normalizedText(_ value: String) -> String? {
        let collapsed = value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")

        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > 140 else { return collapsed }

        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: 139)
        return "\(collapsed[..<endIndex])…"
    }

    private func intValue(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double { return Int(d) }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }

    private func msEpochDate(_ value: Any?) -> Date? {
        guard let ms = doubleValue(value) else { return nil }
        return Date(timeIntervalSince1970: ms / 1_000)
    }

    private func doubleValue(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }
}
