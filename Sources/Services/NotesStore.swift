import Foundation
import Observation

@Observable
@MainActor
public final class NotesStore {
    public private(set) var notes: [NoteDocument] = []
    public var selectedNoteID: UUID?
    public private(set) var processingBlockIDs: Set<UUID> = []

    private let storageURL: URL

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.storageURL = appSupport
                .appendingPathComponent("Cadence", isDirectory: true)
                .appendingPathComponent("notes.json")
        }
        load()
        ensureAtLeastOneNote()
    }

    public var selectedNote: NoteDocument? {
        guard let selectedNoteID else { return notes.first }
        return notes.first(where: { $0.id == selectedNoteID }) ?? notes.first
    }

    public func note(for id: UUID) -> NoteDocument? {
        notes.first(where: { $0.id == id })
    }

    public func block(in noteID: UUID, blockID: UUID) -> SentenceBlock? {
        note(for: noteID)?.blocks.first(where: { $0.id == blockID })
    }

    public func isProcessing(blockID: UUID) -> Bool {
        processingBlockIDs.contains(blockID)
    }

    public func setProcessing(_ isProcessing: Bool, for blockID: UUID) {
        if isProcessing {
            processingBlockIDs.insert(blockID)
        } else {
            processingBlockIDs.remove(blockID)
        }
    }

    @discardableResult
    public func createNewNote() -> NoteDocument {
        if let current = selectedNote, current.isEmpty {
            return current
        }
        let note = NoteDocument()
        notes.insert(note, at: 0)
        selectedNoteID = note.id
        save()
        return note
    }

    public func selectNote(_ id: UUID) {
        guard notes.contains(where: { $0.id == id }) else { return }
        selectedNoteID = id
    }

    public func updateNoteTitle(noteID: UUID, title: String) {
        guard let index = notes.firstIndex(where: { $0.id == noteID }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        notes[index].customTitle = trimmed.isEmpty ? nil : trimmed
        notes[index].updatedAt = .now
        save()
    }

    public func deleteNote(id: UUID) {
        notes.removeAll { $0.id == id }
        if selectedNoteID == id {
            selectedNoteID = notes.first?.id
        }
        ensureAtLeastOneNote()
        save()
    }

    @discardableResult
    public func appendBlock(to noteID: UUID, text: String, rawTranscript: String? = nil) -> SentenceBlock? {
        guard let index = notes.firstIndex(where: { $0.id == noteID }) else { return nil }
        let block = SentenceBlock(text: text, rawTranscript: rawTranscript)
        notes[index].blocks.append(block)
        notes[index].updatedAt = .now
        promoteNoteToTop(noteID: noteID)
        save()
        return block
    }

    public func setInitialPolishedText(noteID: UUID, blockID: UUID, polishedText: String) {
        guard let noteIndex = notes.firstIndex(where: { $0.id == noteID }),
              let blockIndex = notes[noteIndex].blocks.firstIndex(where: { $0.id == blockID }) else {
            return
        }
        notes[noteIndex].blocks[blockIndex].setInitialPolishedText(polishedText)
        notes[noteIndex].updatedAt = .now
        save()
    }

    @discardableResult
    public func applyBlockEdit(noteID: UUID, blockID: UUID, newText: String, command: String? = nil) -> Bool {
        guard let noteIndex = notes.firstIndex(where: { $0.id == noteID }),
              let blockIndex = notes[noteIndex].blocks.firstIndex(where: { $0.id == blockID }) else {
            return false
        }
        let changed = notes[noteIndex].blocks[blockIndex].applyEdit(newText, command: command)
        if changed {
            notes[noteIndex].updatedAt = .now
            save()
        }
        return changed
    }

    @discardableResult
    public func toggleBlockKind(noteID: UUID, blockID: UUID) -> BlockKind? {
        guard let noteIndex = notes.firstIndex(where: { $0.id == noteID }),
              let blockIndex = notes[noteIndex].blocks.firstIndex(where: { $0.id == blockID }) else {
            return nil
        }
        let nextKind: BlockKind = notes[noteIndex].blocks[blockIndex].kind == .prose ? .annotation : .prose
        notes[noteIndex].blocks[blockIndex].kind = nextKind
        notes[noteIndex].blocks[blockIndex].updatedAt = .now
        notes[noteIndex].updatedAt = .now
        save()
        return nextKind
    }

    @discardableResult
    public func undoBlock(noteID: UUID, blockID: UUID) -> Bool {
        guard let noteIndex = notes.firstIndex(where: { $0.id == noteID }),
              let blockIndex = notes[noteIndex].blocks.firstIndex(where: { $0.id == blockID }) else {
            return false
        }
        let changed = notes[noteIndex].blocks[blockIndex].undo()
        if changed {
            notes[noteIndex].updatedAt = .now
            save()
        }
        return changed
    }

    @discardableResult
    public func redoBlock(noteID: UUID, blockID: UUID) -> Bool {
        guard let noteIndex = notes.firstIndex(where: { $0.id == noteID }),
              let blockIndex = notes[noteIndex].blocks.firstIndex(where: { $0.id == blockID }) else {
            return false
        }
        let changed = notes[noteIndex].blocks[blockIndex].redo()
        if changed {
            notes[noteIndex].updatedAt = .now
            save()
        }
        return changed
    }

    @discardableResult
    public func deleteBlock(noteID: UUID, blockID: UUID) -> (block: SentenceBlock, index: Int)? {
        guard let noteIndex = notes.firstIndex(where: { $0.id == noteID }),
              let blockIndex = notes[noteIndex].blocks.firstIndex(where: { $0.id == blockID }) else {
            return nil
        }
        let removed = notes[noteIndex].blocks.remove(at: blockIndex)
        notes[noteIndex].updatedAt = .now
        processingBlockIDs.remove(blockID)
        save()
        return (removed, blockIndex)
    }

    public func restoreBlock(_ block: SentenceBlock, at index: Int, in noteID: UUID) {
        guard let noteIndex = notes.firstIndex(where: { $0.id == noteID }) else { return }
        let safeIndex = min(max(0, index), notes[noteIndex].blocks.count)
        notes[noteIndex].blocks.insert(block, at: safeIndex)
        notes[noteIndex].updatedAt = .now
        save()
    }

    @discardableResult
    public func moveBlock(in noteID: UUID, from sourceID: UUID, to targetID: UUID) -> Bool {
        guard sourceID != targetID,
              let noteIndex = notes.firstIndex(where: { $0.id == noteID }),
              let fromIndex = notes[noteIndex].blocks.firstIndex(where: { $0.id == sourceID }),
              let toIndex = notes[noteIndex].blocks.firstIndex(where: { $0.id == targetID }) else {
            return false
        }
        let block = notes[noteIndex].blocks.remove(at: fromIndex)
        notes[noteIndex].blocks.insert(block, at: toIndex)
        notes[noteIndex].updatedAt = .now
        save()
        return true
    }

    public func moveBlocks(in noteID: UUID, fromOffsets source: IndexSet, toOffset destination: Int) {
        guard let noteIndex = notes.firstIndex(where: { $0.id == noteID }) else { return }
        var blocks = notes[noteIndex].blocks
        let moving = source.sorted().map { blocks[$0] }
        for idx in source.sorted(by: >) {
            blocks.remove(at: idx)
        }
        let adjustedDestination = destination - source.filter { $0 < destination }.count
        let safeDest = min(max(0, adjustedDestination), blocks.count)
        blocks.insert(contentsOf: moving, at: safeDest)
        notes[noteIndex].blocks = blocks
        notes[noteIndex].updatedAt = .now
        save()
    }

    public func surroundingContext(for noteID: UUID, excluding blockID: UUID? = nil) -> String? {
        guard let note = note(for: noteID) else { return nil }
        let relevantBlocks = note.blocks
            .filter { $0.id != blockID && !$0.isAnnotation }
            .suffix(4)
        let joined = relevantBlocks.map(\.text).joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }

    private func promoteNoteToTop(noteID: UUID) {
        guard let index = notes.firstIndex(where: { $0.id == noteID }), index > 0 else { return }
        let note = notes.remove(at: index)
        notes.insert(note, at: 0)
    }

    private func ensureAtLeastOneNote() {
        if notes.isEmpty {
            let blank = NoteDocument()
            notes = [blank]
            selectedNoteID = blank.id
        } else if selectedNoteID == nil || !notes.contains(where: { $0.id == selectedNoteID }) {
            selectedNoteID = notes.first?.id
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let data = try Data(contentsOf: storageURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode([NoteDocument].self, from: data)
            self.notes = decoded.sorted { $0.updatedAt > $1.updatedAt }
            self.selectedNoteID = self.notes.first?.id
        } catch {
            // Start cleanly if saved file is corrupted
            self.notes = []
        }
    }

    private func save() {
        do {
            let directory = storageURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted]
            let data = try encoder.encode(notes)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            // Persistence failure is non-fatal for in-memory session
        }
    }
}
