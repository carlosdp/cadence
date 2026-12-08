import Foundation

public enum BlockKind: String, Codable, Equatable, Sendable {
    case prose
    case annotation
}

public struct BlockEditEntry: Codable, Equatable, Sendable {
    public let command: String
    public let beforeText: String
    public let afterText: String
    public let timestamp: Date

    public init(
        command: String,
        beforeText: String,
        afterText: String,
        timestamp: Date = .now
    ) {
        self.command = command
        self.beforeText = beforeText
        self.afterText = afterText
        self.timestamp = timestamp
    }
}

public struct SentenceBlock: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var kind: BlockKind
    public private(set) var history: [String]
    public private(set) var historyIndex: Int
    public private(set) var editHistory: [BlockEditEntry]
    public var rawTranscript: String?
    public var lastCommand: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        kind: BlockKind = .prose,
        text: String,
        rawTranscript: String? = nil,
        lastCommand: String? = nil,
        editHistory: [BlockEditEntry] = [],
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.kind = kind
        self.history = [text]
        self.historyIndex = 0
        self.editHistory = editHistory
        self.rawTranscript = rawTranscript
        self.lastCommand = lastCommand
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, history, historyIndex, editHistory, rawTranscript, lastCommand, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.kind = try container.decodeIfPresent(BlockKind.self, forKey: .kind) ?? .prose
        self.history = try container.decode([String].self, forKey: .history)
        self.historyIndex = try container.decode(Int.self, forKey: .historyIndex)
        self.editHistory = try container.decodeIfPresent([BlockEditEntry].self, forKey: .editHistory) ?? []
        self.rawTranscript = try container.decodeIfPresent(String.self, forKey: .rawTranscript)
        self.lastCommand = try container.decodeIfPresent(String.self, forKey: .lastCommand)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    public var isAnnotation: Bool {
        kind == .annotation
    }

    public var markdownRepresentation: String {
        switch kind {
        case .prose:
            return text
        case .annotation:
            let lines = text.components(separatedBy: .newlines)
            guard let first = lines.first else { return "" }
            let prefixedFirst = "> [Annotation] \(first)"
            let rest = lines.dropFirst().map { "> \($0)" }
            return ([prefixedFirst] + rest).joined(separator: "\n")
        }
    }

    public var text: String {
        guard history.indices.contains(historyIndex) else {
            return history.last ?? ""
        }
        return history[historyIndex]
    }

    public var canUndo: Bool {
        historyIndex > 0
    }

    public var canRedo: Bool {
        historyIndex < history.count - 1
    }

    public var versionCount: Int {
        history.count
    }

    public var currentVersionNumber: Int {
        historyIndex + 1
    }

    public mutating func setInitialPolishedText(_ polishedText: String) {
        let trimmed = polishedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if history.count == 1 && historyIndex == 0 {
            history[0] = trimmed
            updatedAt = .now
        } else {
            applyEdit(trimmed, command: nil)
        }
    }

    @discardableResult
    public mutating func applyEdit(_ newText: String, command: String? = nil) -> Bool {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousText = text
        guard !trimmed.isEmpty, trimmed != previousText else { return false }

        if historyIndex < history.count - 1 {
            history.removeSubrange((historyIndex + 1)..<history.count)
        }
        history.append(trimmed)
        historyIndex = history.count - 1
        lastCommand = command
        if let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            editHistory.append(BlockEditEntry(command: command, beforeText: previousText, afterText: trimmed))
            if editHistory.count > 10 {
                editHistory.removeFirst(editHistory.count - 10)
            }
        }
        updatedAt = .now
        return true
    }

    @discardableResult
    public mutating func undo() -> Bool {
        guard canUndo else { return false }
        historyIndex -= 1
        updatedAt = .now
        return true
    }

    @discardableResult
    public mutating func redo() -> Bool {
        guard canRedo else { return false }
        historyIndex += 1
        updatedAt = .now
        return true
    }
}

public struct NoteDocument: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var customTitle: String?
    public var blocks: [SentenceBlock]
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        customTitle: String? = nil,
        blocks: [SentenceBlock] = [],
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.customTitle = customTitle
        self.blocks = blocks
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        blocks.isEmpty && (customTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public var displayTitle: String {
        if let customTitle = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !customTitle.isEmpty {
            return customTitle
        }
        guard let firstText = blocks.first?.text.trimmingCharacters(in: .whitespacesAndNewlines),
              !firstText.isEmpty else {
            return "Untitled Note"
        }
        if firstText.count <= 44 {
            return firstText
        }
        let prefix = firstText.prefix(44)
        if let lastSpace = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: lastSpace) > 20 {
            return String(prefix[..<lastSpace]) + "…"
        }
        return String(prefix) + "…"
    }

    public var previewText: String {
        let joined = blocks.map(\.text).joined(separator: " ")
        if joined.isEmpty {
            return "Empty page"
        }
        return joined
    }

    public var hasAnnotations: Bool {
        blocks.contains(where: \.isAnnotation)
    }

    public var fullText: String {
        blocks.map(\.text).joined(separator: "\n\n")
    }

    public var markdownExport: String {
        var sections: [String] = []
        if let title = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            sections.append("# \(title)")
        }
        sections.append(contentsOf: blocks.map(\.markdownRepresentation))
        return sections.joined(separator: "\n\n")
    }

    public var wordCount: Int {
        blocks.reduce(0) { count, block in
            count + block.text.split { $0.isWhitespace || $0.isNewline }.count
        }
    }
}
