import Foundation

/// Metadata captured from a `pi` agent session transcript / live registry.
///
/// `pi` is a file-based coding agent (like Codex): every session writes a
/// JSONL transcript under `~/.pi/agent/sessions/<encoded-cwd>/` and a live
/// process registry file under `~/.pi/agent/statusbridge/registry/<pid>.json`.
/// This struct mirrors `CodexSessionMetadata` / `ClaudeSessionMetadata` so the
/// island surfaces render pi sessions the same way they render other agents.
public struct PiSessionMetadata: Equatable, Codable, Sendable {
    public var transcriptPath: String?
    public var initialUserPrompt: String?
    public var lastUserPrompt: String?
    public var lastAssistantMessage: String?
    public var currentTool: String?
    public var currentToolInputPreview: String?
    public var model: String?
    public var sessionId: String?

    public init(
        transcriptPath: String? = nil,
        initialUserPrompt: String? = nil,
        lastUserPrompt: String? = nil,
        lastAssistantMessage: String? = nil,
        currentTool: String? = nil,
        currentToolInputPreview: String? = nil,
        model: String? = nil,
        sessionId: String? = nil
    ) {
        self.transcriptPath = transcriptPath
        self.initialUserPrompt = initialUserPrompt
        self.lastUserPrompt = lastUserPrompt
        self.lastAssistantMessage = lastAssistantMessage
        self.currentTool = currentTool
        self.currentToolInputPreview = currentToolInputPreview
        self.model = model
        self.sessionId = sessionId
    }

    public var isEmpty: Bool {
        transcriptPath == nil
            && initialUserPrompt == nil
            && lastUserPrompt == nil
            && lastAssistantMessage == nil
            && currentTool == nil
            && currentToolInputPreview == nil
            && model == nil
            && sessionId == nil
    }
}
