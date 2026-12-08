import Foundation
import Testing
@testable import Cadence

@Suite("Cadence Core Tests")
struct CadenceTests {

    @Test("SentenceBlock supports per-block undo, redo, and history branching")
    func blockUndoRedo() {
        var block = SentenceBlock(text: "First draft.", rawTranscript: "um first draft")
        #expect(block.text == "First draft.")
        #expect(!block.canUndo)
        #expect(!block.canRedo)

        let didApplySecond = block.applyEdit("Second draft.", command: "Make it punchier")
        #expect(didApplySecond)
        #expect(block.text == "Second draft.")
        #expect(block.canUndo)
        #expect(!block.canRedo)
        #expect(block.currentVersionNumber == 2)
        #expect(block.versionCount == 2)

        let didApplyThird = block.applyEdit("Third draft.", command: "Tighten")
        #expect(didApplyThird)
        #expect(block.currentVersionNumber == 3)

        let didUndo1 = block.undo()
        #expect(didUndo1)
        #expect(block.text == "Second draft.")
        #expect(block.canUndo)
        #expect(block.canRedo)

        let didUndo2 = block.undo()
        #expect(didUndo2)
        #expect(block.text == "First draft.")
        #expect(!block.canUndo)
        #expect(block.canRedo)

        let didRedo = block.redo()
        #expect(didRedo)
        #expect(block.text == "Second draft.")

        // New edit from middle of history truncates future redo stack
        let didBranch = block.applyEdit("Branched draft.", command: "Change tone")
        #expect(didBranch)
        #expect(block.text == "Branched draft.")
        #expect(!block.canRedo)
        #expect(block.versionCount == 3)
        #expect(block.currentVersionNumber == 3)
    }

    @Test("NotesStore manages notes, block reordering, deletion, and disk persistence")
    @MainActor
    func notesStoreLifecycle() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CadenceTests-\(UUID().uuidString)", isDirectory: true)
        let storageURL = tempDir.appendingPathComponent("notes.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = NotesStore(storageURL: storageURL)
        #expect(store.notes.count == 1)
        let firstNote = try #require(store.selectedNote)
        #expect(firstNote.isEmpty)

        // Creating a new note while on an empty note reuses it cleanly
        let reused = store.createNewNote()
        #expect(reused.id == firstNote.id)

        // Append three blocks
        let b1 = try #require(store.appendBlock(to: firstNote.id, text: "One."))
        let b2 = try #require(store.appendBlock(to: firstNote.id, text: "Two."))
        let b3 = try #require(store.appendBlock(to: firstNote.id, text: "Three."))

        // Reorder: move Three to One's position
        #expect(store.moveBlock(in: firstNote.id, from: b3.id, to: b1.id))
        let reordered = try #require(store.note(for: firstNote.id)).blocks.map(\.id)
        #expect(reordered == [b3.id, b1.id, b2.id])

        // Edit and undo per block
        #expect(store.applyBlockEdit(noteID: firstNote.id, blockID: b1.id, newText: "One, revised.", command: "Add revised"))
        #expect(store.block(in: firstNote.id, blockID: b1.id)?.text == "One, revised.")
        #expect(store.undoBlock(noteID: firstNote.id, blockID: b1.id))
        #expect(store.block(in: firstNote.id, blockID: b1.id)?.text == "One.")
        #expect(store.redoBlock(noteID: firstNote.id, blockID: b1.id))
        #expect(store.block(in: firstNote.id, blockID: b1.id)?.text == "One, revised.")

        // Delete & restore block
        let removed = try #require(store.deleteBlock(noteID: firstNote.id, blockID: b2.id))
        #expect(store.note(for: firstNote.id)?.blocks.count == 2)
        store.restoreBlock(removed.block, at: removed.index, in: firstNote.id)
        #expect(store.note(for: firstNote.id)?.blocks.count == 3)

        // Create second note now that first is non-empty
        let secondNote = store.createNewNote()
        #expect(secondNote.id != firstNote.id)
        #expect(store.notes.count == 2)

        // Reload from disk and verify persistence
        let reloaded = NotesStore(storageURL: storageURL)
        #expect(reloaded.notes.count == 2)
        let persistedFirst = try #require(reloaded.note(for: firstNote.id))
        #expect(persistedFirst.blocks.map(\.text) == ["Three.", "One, revised.", "Two."])
    }

    @Test("LocalLLMService heuristic cleanup and fallback commands work cleanly")
    func heuristicCleanup() {
        let cleaned = LocalLLMService.heuristicPolish("  um, I think uh this reads much better  ")
        #expect(cleaned == "I think this reads much better.")

        #expect(LocalLLMService.heuristicEdit(currentText: "Hello world.", command: "delete this") == .deleteRequested)
        #expect(LocalLLMService.heuristicEdit(currentText: "Hello world.", command: "make it uppercase") == .updated("HELLO WORLD."))
        #expect(LocalLLMService.sanitizeModelOutput("<dictation>\"Hello there.\"</dictation>") == "Hello there.")
    }

    @Test("DictationTranscriptAccumulator preserves speech across mid-hold pauses, resets, and suffix truncations")
    func dictationAccumulatorPreservesAcrossPauses() {
        var acc = DictationTranscriptAccumulator()

        // 1. Normal progressive partial updates at same start timestamp should refine in-place (not duplicate)
        acc.ingest(transcript: "I think we need", firstSegmentTimestamp: 0.2, lastSegmentEndTimestamp: 1.1)
        acc.ingest(transcript: "I think we need to design a system", firstSegmentTimestamp: 0.2, lastSegmentEndTimestamp: 2.4)
        #expect(acc.fullTranscript == "I think we need to design a system")

        // 2. Legitimate minor tail refinement ("two day" -> "today") refines in-place without duplicating
        var refineAcc = DictationTranscriptAccumulator()
        refineAcc.ingest(transcript: "I think we should go to two day", firstSegmentTimestamp: 0.2, lastSegmentEndTimestamp: 2.0)
        refineAcc.ingest(transcript: "I think we should go today", firstSegmentTimestamp: 0.2, lastSegmentEndTimestamp: 2.1)
        #expect(refineAcc.fullTranscript == "I think we should go today")

        // 3. Mid-hold reset where second half starts with the SAME stop word ("I") and timestamps reset near 0!
        var collapseAcc = DictationTranscriptAccumulator()
        collapseAcc.ingest(
            transcript: "I think the main issue with these models is that they do not generalize well to new environments",
            firstSegmentTimestamp: 0.2,
            lastSegmentEndTimestamp: 4.8
        )
        collapseAcc.ingest(transcript: "I", firstSegmentTimestamp: 0.15, lastSegmentEndTimestamp: 0.4)
        collapseAcc.ingest(transcript: "I also think we need better simulation", firstSegmentTimestamp: 0.15, lastSegmentEndTimestamp: 2.2)
        #expect(collapseAcc.fullTranscript == "I think the main issue with these models is that they do not generalize well to new environments I also think we need better simulation")

        // 4. Mid-hold or finalization suffix truncation: iOS drops first half and returns only second half
        var suffixAcc = DictationTranscriptAccumulator()
        suffixAcc.ingest(
            transcript: "First we test the policy in simulation. Then we deploy it on the real robot.",
            firstSegmentTimestamp: 0.2,
            lastSegmentEndTimestamp: 5.5
        )
        suffixAcc.ingest(
            transcript: "Then we deploy it on the real robot and measure recovery.",
            firstSegmentTimestamp: 0.2,
            lastSegmentEndTimestamp: 3.1
        )
        #expect(suffixAcc.fullTranscript == "First we test the policy in simulation. Then we deploy it on the real robot and measure recovery.")

        // 5. Disjoint reset even when both halves share many common words ("the", "is", "that", "policy", "robot")
        var stopWordAcc = DictationTranscriptAccumulator()
        stopWordAcc.ingest(
            transcript: "The problem with the policy is that the robot falls over when pushed",
            firstSegmentTimestamp: 0,
            lastSegmentEndTimestamp: 0
        )
        stopWordAcc.ingest(
            transcript: "And the other thing is that when we change the model the robot acts better",
            firstSegmentTimestamp: 0,
            lastSegmentEndTimestamp: 0
        )
        #expect(stopWordAcc.fullTranscript == "The problem with the policy is that the robot falls over when pushed And the other thing is that when we change the model the robot acts better")

        // 6. Fuzzy seam suffix truncation (7-word opening dropped + first word of remaining 13-word tail slightly revised!)
        var fuzzySuffixAcc = DictationTranscriptAccumulator()
        fuzzySuffixAcc.ingest(
            transcript: "This is a drafting tool for Duo. It allows you to draft article text on the go and pass it to an agent.",
            firstSegmentTimestamp: 0.2,
            lastSegmentEndTimestamp: 6.0
        )
        fuzzySuffixAcc.ingest(
            transcript: "And allows you to draft article text on the go and pass it to an agent for publishing.",
            firstSegmentTimestamp: 0.2,
            lastSegmentEndTimestamp: 4.5
        )
        #expect(fuzzySuffixAcc.fullTranscript.contains("This is a drafting tool for Duo."))
        #expect(fuzzySuffixAcc.fullTranscript.contains("pass it to an agent for publishing."))

        // 7. Short 2-3 word phrase before pause is preserved when disjoint words follow
        var shortPrePauseAcc = DictationTranscriptAccumulator()
        shortPrePauseAcc.ingest(transcript: "For this project", firstSegmentTimestamp: 0, lastSegmentEndTimestamp: 0)
        shortPrePauseAcc.ingest(transcript: "we want local AI editing", firstSegmentTimestamp: 0, lastSegmentEndTimestamp: 0)
        #expect(shortPrePauseAcc.fullTranscript == "For this project we want local AI editing")

        // 8. Standard timestamp jump forward after a pause
        acc.ingest(transcript: "create a good policy", firstSegmentTimestamp: 4.5, lastSegmentEndTimestamp: 5.8)
        acc.ingest(transcript: "create a good policy that can resist pushes", firstSegmentTimestamp: 4.5, lastSegmentEndTimestamp: 7.2)
        #expect(acc.fullTranscript == "I think we need to design a system create a good policy that can resist pushes")
    }

    @Test("StreamingSpeechBuffer accumulates finalized SpeechAnalyzer chunks without ever dropping earlier speech")
    func streamingSpeechBufferPreservesAllChunks() {
        var buffer = StreamingSpeechBuffer()

        buffer.ingest(text: "This is Cadence", isFinal: false, rangeStartSeconds: 0.0, rangeEndSeconds: 1.2)
        #expect(buffer.combinedTranscript == "This is Cadence")

        buffer.ingest(text: "This is Cadence, a writing app.", isFinal: true, rangeStartSeconds: 0.0, rangeEndSeconds: 2.5)
        #expect(buffer.combinedTranscript == "This is Cadence, a writing app.")

        // Long pause followed by second utterance — volatile preview updates only the tail
        buffer.ingest(text: "Optimized for iPhone", isFinal: false, rangeStartSeconds: 5.0, rangeEndSeconds: 6.4)
        #expect(buffer.combinedTranscript == "This is Cadence, a writing app. Optimized for iPhone")

        buffer.ingest(text: "Optimized for iPhone Duo.", isFinal: true, rangeStartSeconds: 5.0, rangeEndSeconds: 7.2)
        #expect(buffer.combinedTranscript == "This is Cadence, a writing app. Optimized for iPhone Duo.")

        // Duplicate final range does not double-append
        buffer.ingest(text: "Optimized for iPhone Duo.", isFinal: true, rangeStartSeconds: 5.0, rangeEndSeconds: 7.2)
        #expect(buffer.combinedTranscript == "This is Cadence, a writing app. Optimized for iPhone Duo.")
    }

    @Test("LocalLLMService rejects refusals, previous-block bleed, and truncated outputs")
    @MainActor
    func polishValidationAndShortDictations() async {
        let service = LocalLLMService()

        // Pure verbal fillers return empty rather than leaking context or refusing
        #expect(await service.polishDictation(rawTranscript: "um") == "")
        #expect(await service.polishDictation(rawTranscript: "uh, hmm") == "")

        // Short 1-3 word dictations polish cleanly without hallucination
        #expect(await service.polishDictation(rawTranscript: "yes") == "Yes.")
        #expect(await service.polishDictation(rawTranscript: "video here") == "Video here.")

        // Validation guards
        #expect(!LocalLLMService.isValidPolishedOutput(
            raw: "put a video here",
            candidate: "I'm sorry, I cannot provide a response without more context."
        ))
        #expect(!LocalLLMService.isValidPolishedOutput(
            raw: "put a video here",
            candidate: "The problem with tracker policies is that domain randomization fails on hardware."
        ))
        #expect(!LocalLLMService.isValidPolishedOutput(
            raw: "First we show how the tracker policy handles unexpected pushes in simulation. Then we mention that real world friction is harder to model accurately.",
            candidate: "Real-world friction is harder to model accurately."
        ))
        #expect(LocalLLMService.isValidPolishedOutput(
            raw: "First we show how the tracker policy handles unexpected pushes in simulation. Then we mention that real world friction is harder to model accurately.",
            candidate: "First, we show how the tracker policy handles unexpected pushes in simulation. Then, we mention that real-world friction is harder to model accurately."
        ))
    }

    @Test("LocalLLMService live on-device polish preserves long multi-sentence dictations cleanly")
    @MainActor
    func liveOnDevicePolishCleanOutput() async {
        let service = LocalLLMService()
        guard service.isModelAvailable else { return }

        let shortRaw = "um I think we need to uh create a good policy that can resist pushes"
        let shortResult = await service.polishDictation(rawTranscript: shortRaw)
        #expect(!shortResult.isEmpty)
        #expect(!shortResult.contains("{"))
        #expect(!shortResult.contains("JSON"))
        #expect(!shortResult.contains("Respond using"))
        #expect(!shortResult.contains("**Note"))
        #expect(shortResult.lowercased().contains("policy"))

        let longRaw = "First we want to show how the tracker policy handles unexpected pushes in simulation and then we should also mention that real world friction is much harder to model accurately so we need a separate video clip for that part"
        let longResult = await service.polishDictation(rawTranscript: longRaw)
        #expect(longResult.lowercased().contains("simulation"))
        #expect(longResult.lowercased().contains("pushes"))
        #expect(longResult.lowercased().contains("friction"))
        #expect(longResult.lowercased().contains("video"))
    }

    @Test("LocalLLMService live on-device editing eliminates duplicate sentences and supports multi-turn follow-ups")
    @MainActor
    func liveOnDeviceEditingWithContext() async throws {
        let service = LocalLLMService()
        guard service.isModelAvailable else { return }

        let blockID = UUID()
        service.beginEditSession(for: blockID)
        defer { service.endEditSession() }

        let input = "We need a strong policy that can resist pushes. We also need to make sure we create a good policy that can resist pushes."
        let outcome1 = await service.editBlock(
            blockID: blockID,
            currentText: input,
            spokenCommand: "eliminate the last duplicate sentence"
        )
        guard case .updated(let revised1) = outcome1 else {
            Issue.record("Expected updated text for duplicate removal, got: \(outcome1)")
            return
        }
        #expect(revised1.count < input.count)
        #expect(!revised1.contains("<command>"))

        // Multi-turn follow-up edit on the same block session
        let outcome2 = await service.editBlock(
            blockID: blockID,
            currentText: revised1,
            spokenCommand: "change policy to framework"
        )
        guard case .updated(let revised2) = outcome2 else {
            Issue.record("Expected updated text for follow-up edit, got: \(outcome2)")
            return
        }
        #expect(revised2.lowercased().contains("framework"))
    }

    @Test("Annotation blocks toggle, persist, exclude from prose context, and export as Markdown")
    @MainActor
    func annotationBlocksAndMarkdownExport() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CadenceAnnotations-\(UUID().uuidString)", isDirectory: true)
        let storageURL = tempDir.appendingPathComponent("notes.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = NotesStore(storageURL: storageURL)
        let note = try #require(store.selectedNote)
        store.updateNoteTitle(noteID: note.id, title: "Demo Script")

        let b1 = try #require(store.appendBlock(to: note.id, text: "Here is the intro paragraph."))
        let b2 = try #require(store.appendBlock(to: note.id, text: "Insert a video of the robot walking here."))
        let b3 = try #require(store.appendBlock(to: note.id, text: "And here is the closing thought."))

        let newKind = store.toggleBlockKind(noteID: note.id, blockID: b2.id)
        #expect(newKind == .annotation)

        // Prose surrounding context skips annotation blocks
        let ctx = store.surroundingContext(for: note.id, excluding: b3.id)
        #expect(ctx == "Here is the intro paragraph.")

        // Reload from disk and verify Markdown export
        let reloaded = NotesStore(storageURL: storageURL)
        let persisted = try #require(reloaded.note(for: note.id))
        #expect(persisted.hasAnnotations)
        #expect(persisted.blocks[1].kind == .annotation)

        let expectedMarkdown = """
        # Demo Script

        Here is the intro paragraph.

        > [Annotation] Insert a video of the robot walking here.

        And here is the closing thought.
        """
        #expect(persisted.markdownExport == expectedMarkdown)

        // Toggle back to prose
        #expect(reloaded.toggleBlockKind(noteID: note.id, blockID: b2.id) == .prose)
        #expect(!(try #require(reloaded.note(for: note.id)).hasAnnotations))
    }
}
