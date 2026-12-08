import Foundation
import FoundationModels
import Observation

public enum BlockEditOutcome: Equatable, Sendable {
    case updated(String)
    case deleteRequested
    case unchanged(String?)
}

@Observable
@MainActor
public final class LocalLLMService {
    public private(set) var isModelAvailable = false
    public private(set) var availabilityLabel = "Checking On-Device AI…"

    private var warmPolishSession: LanguageModelSession?
    private var warmEditSession: LanguageModelSession?

    // Multi-turn editing session bound to the currently focused block
    private var activeEditBlockID: UUID?
    private var activeEditSession: LanguageModelSession?
    private var activeSessionHasTurns = false
    private var pendingUserRevisionNote: String?

    private static let deleteSentinel = "DELETE_BLOCK"

    nonisolated private static let stopWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "then", "is", "are", "was", "were",
        "be", "been", "being", "to", "of", "in", "on", "at", "for", "with", "by", "from",
        "that", "this", "these", "those", "it", "its", "i", "me", "my", "we", "our",
        "you", "your", "they", "them", "their", "he", "she", "as", "do", "does", "did",
        "have", "has", "had", "just", "like", "um", "uh", "er", "well", "yeah", "okay", "ok"
    ]

    nonisolated private static let refusalPrefixes: [String] = [
        "i'm sorry",
        "i am sorry",
        "i cannot",
        "i can't",
        "sorry, i",
        "as an ai",
        "could you please provide",
        "please provide more",
        "here is the cleaned",
        "here's the cleaned",
        "sure, here"
    ]

    // Note: Keep a blank line before "Rules:" — Apple's FoundationModels language detector
    // rejects instructions where "Rules:" immediately follows a single newline.
    private static let polishInstructions = """
    You clean up raw voice dictation into natural written English.

    Rules:
    - Fix punctuation, capitalization, homophones, filler words (um, uh), and brief mid-sentence restarts.
    - Preserve EVERY sentence, thought, and detail from the beginning to the end. Never summarize, shorten, or drop earlier sentences.
    - Keep the speaker's exact meaning, facts, and voice. Never add new ideas or commentary.
    - Output ONLY the cleaned text. No labels, no quotes, no notes.

    Example 1:
    Raw: um I think we should meet on Tuesday no wait Wednesday afternoon to review the draft
    Clean: I think we should meet on Wednesday afternoon to review the draft.

    Example 2:
    Raw: first we want to show how the policy handles pushes in simulation and then we should also mention that real world friction is harder to model so we need a separate video clip for that
    Clean: First, we want to show how the policy handles pushes in simulation. Then, we should also mention that real-world friction is harder to model, so we need a separate video clip for that.
    """

    private static let editInstructions = """
    You are a direct text editor. You receive a paragraph and an editing instruction, and you output ONLY the edited paragraph.

    Rules:
    - Always make the requested edit to the text.
    - If asked to remove a duplicate, repeated, or redundant sentence, delete the repeated sentence even if phrased slightly differently.
    - If asked to delete the entire block, output exactly: DELETE_BLOCK
    - Pay attention to previous edit turns in this conversation when the user refines or follows up on an earlier edit.
    - Output ONLY the final edited text. No explanation, no intro, no quotes.

    Example 1:
    Input: We should launch early. We should really launch early so we can learn.
    Edit: eliminate the last duplicate sentence
    Output: We should launch early.

    Example 2:
    Input: The prototype feels very smooth and really responsive when you drag blocks around the page.
    Edit: make this much shorter and punchier
    Output: Dragging blocks across the page feels smooth and responsive.
    """

    public init() {
        refreshAvailability()
    }

    public func refreshAvailability() {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            isModelAvailable = true
            availabilityLabel = "On-Device AI"
        case .unavailable(let reason):
            isModelAvailable = false
            switch reason {
            case .appleIntelligenceNotEnabled:
                availabilityLabel = "Enable Apple Intelligence"
            case .modelNotReady:
                availabilityLabel = "Preparing On-Device AI…"
            case .deviceNotEligible:
                availabilityLabel = "Basic Cleanup"
            @unknown default:
                availabilityLabel = "Basic Cleanup"
            }
        }
    }

    public func prewarm() {
        refreshAvailability()
        guard isModelAvailable else { return }

        if warmPolishSession == nil {
            let session = makePolishSession()
            session.prewarm()
            warmPolishSession = session
        }
        if warmEditSession == nil {
            let session = makeEditSession()
            session.prewarm()
            warmEditSession = session
        }
    }

    public func beginEditSession(for blockID: UUID) {
        refreshAvailability()
        activeEditBlockID = blockID
        activeSessionHasTurns = false
        pendingUserRevisionNote = nil

        guard isModelAvailable else {
            activeEditSession = nil
            return
        }
        let session = warmEditSession ?? makeEditSession()
        warmEditSession = nil
        session.prewarm()
        activeEditSession = session
    }

    public func noteUserRevertedEdit(blockID: UUID, direction: String) {
        guard activeEditBlockID == blockID else { return }
        pendingUserRevisionNote = "Note: The user just \(direction) the previous edit."
    }

    public func endEditSession() {
        activeEditBlockID = nil
        activeEditSession = nil
        activeSessionHasTurns = false
        pendingUserRevisionNote = nil

        if isModelAvailable && warmEditSession == nil {
            let next = makeEditSession()
            next.prewarm()
            warmEditSession = next
        }
    }

    /// Polishes ONLY the newly spoken raw transcript — deliberately never includes previous blocks
    /// so prior notes can never leak into a short dictation.
    public func polishDictation(rawTranscript: String) async -> String {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Discard pure verbal-filler accidents (e.g. accidental brief tap picking up "um" / "uh")
        let meaningfulHeuristic = Self.heuristicPolish(trimmed)
        guard !meaningfulHeuristic.isEmpty else { return "" }

        // Very short dictations (1-3 words) polish deterministically at 0ms with zero LLM refusal/hallucination risk
        let meaningfulWords = Self.normalizedWords(meaningfulHeuristic)
        guard meaningfulWords.count >= 4 else {
            return meaningfulHeuristic
        }

        refreshAvailability()
        guard isModelAvailable else {
            return meaningfulHeuristic
        }

        let session = warmPolishSession ?? makePolishSession()
        warmPolishSession = nil
        defer {
            let nextSession = makePolishSession()
            nextSession.prewarm()
            warmPolishSession = nextSession
        }

        let prompt = "Raw: \(trimmed)\nClean:"

        do {
            let options = GenerationOptions(temperature: 0.2)
            let response = try await session.respond(to: prompt, options: options)
            let candidate = Self.sanitizeModelOutput(response.content)

            if Self.isValidPolishedOutput(raw: trimmed, candidate: candidate) {
                return candidate
            }

            // If the model dropped part of a longer dictation or produced boilerplate, retry once strictly
            let retrySession = makePolishSession()
            let strictPrompt = """
            Fix only punctuation, capitalization, and filler words. Keep EVERY sentence and detail from the start to the end without omitting anything.

            Raw: \(trimmed)
            Clean:
            """
            let retryResponse = try await retrySession.respond(to: strictPrompt, options: GenerationOptions(temperature: 0.1))
            let retryCandidate = Self.sanitizeModelOutput(retryResponse.content)

            if Self.isValidPolishedOutput(raw: trimmed, candidate: retryCandidate) {
                return retryCandidate
            }

            return meaningfulHeuristic
        } catch {
            return meaningfulHeuristic
        }
    }

    public func editBlock(
        blockID: UUID = UUID(),
        currentText: String,
        spokenCommand: String,
        priorEdits: [BlockEditEntry] = []
    ) async -> BlockEditOutcome {
        let command = spokenCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return .unchanged("No command heard.") }

        refreshAvailability()
        guard isModelAvailable else {
            return Self.heuristicEdit(currentText: currentText, command: command)
        }

        // Reuse the live multi-turn session for this focused block so prior commands stay in context
        if activeEditBlockID != blockID || activeEditSession == nil {
            beginEditSession(for: blockID)
        }

        let prompt = buildEditPrompt(
            currentText: currentText,
            command: command,
            priorEdits: priorEdits,
            includePersistedHistory: !activeSessionHasTurns
        )
        pendingUserRevisionNote = nil

        do {
            guard let session = activeEditSession else {
                return Self.heuristicEdit(currentText: currentText, command: command)
            }

            let firstResult = try await executeEditTurn(
                session: session,
                prompt: prompt,
                currentText: currentText,
                temperature: 0.3
            )
            activeSessionHasTurns = true

            if case .unchanged = firstResult {
                // Retry once on the same session when the model echoed Input unchanged
                let retryPrompt = """
                Your previous Output was identical to Input.
                Re-read the Edit instruction carefully and actually modify Input to satisfy it:
                Input: \(currentText)
                Edit: \(command)
                Output:
                """
                let retryResult = try await executeEditTurn(
                    session: session,
                    prompt: retryPrompt,
                    currentText: currentText,
                    temperature: 0.5
                )
                return retryResult
            }

            return firstResult
        } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
            let fresh = makeEditSession()
            activeEditSession = fresh
            activeSessionHasTurns = false
            let freshPrompt = buildEditPrompt(
                currentText: currentText,
                command: command,
                priorEdits: Array(priorEdits.suffix(3)),
                includePersistedHistory: true
            )
            do {
                let result = try await executeEditTurn(
                    session: fresh,
                    prompt: freshPrompt,
                    currentText: currentText,
                    temperature: 0.3
                )
                activeSessionHasTurns = true
                return result
            } catch {
                return .unchanged("Couldn't apply edit: \(error.localizedDescription)")
            }
        } catch {
            return .unchanged("Couldn't apply edit: \(error.localizedDescription)")
        }
    }

    private func executeEditTurn(
        session: LanguageModelSession,
        prompt: String,
        currentText: String,
        temperature: Double
    ) async throws -> BlockEditOutcome {
        let response = try await session.respond(
            to: prompt,
            options: GenerationOptions(temperature: temperature)
        )
        let revised = Self.sanitizeModelOutput(response.content)
        if revised.uppercased() == Self.deleteSentinel || revised.uppercased().contains(Self.deleteSentinel) {
            return .deleteRequested
        }
        if revised.isEmpty || Self.isEffectivelyUnchanged(revised, currentText) {
            return .unchanged("Couldn't find anything to change—try rephrasing.")
        }
        return .updated(revised)
    }

    private func buildEditPrompt(
        currentText: String,
        command: String,
        priorEdits: [BlockEditEntry],
        includePersistedHistory: Bool
    ) -> String {
        var sections: [String] = []

        if includePersistedHistory, !priorEdits.isEmpty {
            let recent = priorEdits.suffix(4)
                .map { "- Requested \"\($0.command)\" -> \"\($0.afterText)\"" }
                .joined(separator: "\n")
            sections.append("Previous edits already made to this block:\n\(recent)")
        }

        if let note = pendingUserRevisionNote {
            sections.append(note)
        }

        sections.append("""
        Input: \(currentText)
        Edit: \(command)
        Output:
        """)

        return sections.joined(separator: "\n\n")
    }

    private func makePolishSession() -> LanguageModelSession {
        LanguageModelSession(model: .default, instructions: Self.polishInstructions)
    }

    private func makeEditSession() -> LanguageModelSession {
        LanguageModelSession(model: .default, instructions: Self.editInstructions)
    }

    /// Guards against LLM refusals, hallucinated expansion, and dropping the beginning of longer dictations.
    public nonisolated static func isValidPolishedOutput(raw: String, candidate: String) -> Bool {
        let trimmedCandidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCandidate.isEmpty else { return false }

        let lower = trimmedCandidate.lowercased()
        for prefix in refusalPrefixes where lower.hasPrefix(prefix) {
            return false
        }

        let rawWords = normalizedWords(heuristicPolish(raw))
        let candidateWords = normalizedWords(trimmedCandidate)
        guard !rawWords.isEmpty, !candidateWords.isEmpty else { return false }

        // Reject hallucinated expansion
        let maxAllowedWords = max(rawWords.count * 2 + 4, rawWords.count + 14)
        if candidateWords.count > maxAllowedWords {
            return false
        }

        // For longer dictations, reject truncation or dropping the first half of what was spoken
        if rawWords.count >= 8 {
            if Double(candidateWords.count) < Double(rawWords.count) * 0.55 {
                return false
            }

            let firstHalfRaw = Array(rawWords.prefix(rawWords.count / 2))
            let firstHalfContent = firstHalfRaw.filter { !stopWords.contains($0) && $0.count > 2 }
            if firstHalfContent.count >= 3 {
                let candidateSet = Set(candidateWords)
                let retained = firstHalfContent.filter { candidateSet.contains($0) }.count
                let retentionRatio = Double(retained) / Double(firstHalfContent.count)
                if retentionRatio < 0.40 {
                    return false
                }
            }
        }

        // Ensure candidate actually reflects the raw dictation rather than unrelated hallucinated text
        let rawContent = rawWords.filter { !stopWords.contains($0) && $0.count > 2 }
        if !rawContent.isEmpty {
            let candidateSet = Set(candidateWords)
            let overlap = rawContent.filter { candidateSet.contains($0) }.count
            if Double(overlap) / Double(rawContent.count) < 0.35 {
                return false
            }
        }

        return true
    }

    private nonisolated static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private nonisolated static func isEffectivelyUnchanged(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines) == b.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public nonisolated static func sanitizeModelOutput(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip accidental echoed prompt prefixes
        for prefix in ["Output:", "Clean:", "Revised:", "Updated text:"] {
            if cleaned.lowercased().hasPrefix(prefix.lowercased()) {
                cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Strip any echoed XML wrapper tags
        let tags = ["dictation", "block", "revised", "output", "text"]
        for tag in tags {
            cleaned = cleaned.replacingOccurrences(of: "<\(tag)>", with: "", options: .caseInsensitive)
            cleaned = cleaned.replacingOccurrences(of: "</\(tag)>", with: "", options: .caseInsensitive)
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip wrapping quotation marks
        if cleaned.count >= 2,
           (cleaned.hasPrefix("\"") && cleaned.hasSuffix("\"")) ||
           (cleaned.hasPrefix("“") && cleaned.hasSuffix("”")) {
            cleaned = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned
    }

    public nonisolated static func heuristicPolish(_ raw: String) -> String {
        var text = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        text = text.replacingOccurrences(
            of: #"(?i)\b(um+|uh+|er+|hmm+)\b[,\s]*"#,
            with: "",
            options: .regularExpression
        )
        text = text
            .replacingOccurrences(of: #"\s+([.,!?;:])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ",;:"))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let first = text.first else { return "" }
        text = first.uppercased() + text.dropFirst()

        if let last = text.last, !".!?\"'”".contains(last) {
            text.append(".")
        }
        return text
    }

    public nonisolated static func heuristicEdit(currentText: String, command: String) -> BlockEditOutcome {
        let lower = command.lowercased()
        if lower.contains("delete") || lower.contains("remove this") || lower == "remove" {
            return .deleteRequested
        }
        if lower.contains("uppercase") || lower.contains("all caps") {
            return .updated(currentText.uppercased())
        }
        if lower.contains("lowercase") {
            return .updated(currentText.lowercased())
        }
        return .unchanged("On-device Apple Intelligence is unavailable on this device.")
    }
}
