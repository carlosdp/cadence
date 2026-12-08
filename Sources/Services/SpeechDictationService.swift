@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Observation
import os
@preconcurrency import Speech

// MARK: - Streaming Transcript Accumulator (for SpeechAnalyzer + hardened SFSpeechRecognizer fallback)

public struct DictationTranscriptAccumulator: Sendable {
    public private(set) var committedParts: [String] = []
    public private(set) var currentPart: String = ""
    private var currentFirstTimestamp: TimeInterval?
    private var currentLastEndTimestamp: TimeInterval = 0

    private static let stopWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "then", "is", "are", "was", "were",
        "be", "been", "being", "to", "of", "in", "on", "at", "for", "with", "by", "from",
        "that", "this", "these", "those", "it", "its", "i", "me", "my", "we", "our",
        "you", "your", "they", "them", "their", "he", "she", "as", "do", "does", "did",
        "have", "has", "had", "just", "like", "um", "uh", "er", "well", "yeah", "okay", "ok"
    ]

    public init() {}

    public var fullTranscript: String {
        let rawParts = committedParts + (currentPart.isEmpty ? [] : [currentPart])
        return Self.joinPartsDeduplicatingBoundary(rawParts)
    }

    public mutating func ingest(
        transcript: String,
        firstSegmentTimestamp: TimeInterval?,
        lastSegmentEndTimestamp: TimeInterval?
    ) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if !currentPart.isEmpty {
            // 1. Check if the recognizer dropped the beginning of currentPart and returned only a tail/suffix
            //    (including fuzzy matches where the first word of the remaining half was slightly revised).
            if let preservedPrefix = Self.extractPrefixBeforeSuffixMatch(previous: currentPart, incoming: trimmed) {
                committedParts.append(preservedPrefix)
                currentPart = trimmed
                currentFirstTimestamp = (firstSegmentTimestamp ?? 0) > 0 ? firstSegmentTimestamp : nil
                currentLastEndTimestamp = max(0, lastSegmentEndTimestamp ?? 0)
                return
            }

            // 2. Check if the recognizer reset to a brand-new post-pause utterance.
            if Self.shouldCommitPreviousAsReset(
                previous: currentPart,
                incoming: trimmed,
                prevFirstTS: currentFirstTimestamp,
                prevLastEndTS: currentLastEndTimestamp,
                firstTS: firstSegmentTimestamp
            ) {
                commitCurrent()
            }
        }

        currentPart = trimmed
        if let firstSegmentTimestamp, firstSegmentTimestamp > 0 {
            if currentFirstTimestamp == nil {
                currentFirstTimestamp = firstSegmentTimestamp
            }
        }
        if let lastSegmentEndTimestamp, lastSegmentEndTimestamp > 0 {
            currentLastEndTimestamp = max(currentLastEndTimestamp, lastSegmentEndTimestamp)
        }
    }

    public mutating func commitCurrent() {
        let trimmed = currentPart.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            committedParts.append(trimmed)
        }
        currentPart = ""
        currentFirstTimestamp = nil
        currentLastEndTimestamp = 0
    }

    public mutating func reset() {
        committedParts.removeAll()
        currentPart = ""
        currentFirstTimestamp = nil
        currentLastEndTimestamp = 0
    }

    /// Detects when `incoming` starts by matching a non-leading suffix of `previous`
    /// (meaning the recognizer dropped the first part of `previous` and kept/extended only the second half).
    /// Handles BOTH exact suffix matches AND fuzzy matches where 1-2 words at the seam were revised
    /// (e.g. "It allows you..." -> "And allows you..." or "Allows you...").
    private static func extractPrefixBeforeSuffixMatch(previous: String, incoming: String) -> String? {
        let prevTokens = tokenizedSpans(previous)
        let nextWords = normalizedWords(incoming)

        guard prevTokens.count >= 5, nextWords.count >= 2 else { return nil }

        // If incoming still matches the opening of previous, the prefix wasn't dropped.
        let leadCheckCount = min(2, min(prevTokens.count, nextWords.count))
        if (0..<leadCheckCount).allSatisfy({ prevTokens[$0].normalized == nextWords[$0] }) {
            return nil
        }

        let maxStart = prevTokens.count - 2
        guard maxStart >= 2 else { return nil }

        var bestStartIdx: Int?
        var bestScore: Double = 0

        for startIdx in 2...maxStart {
            let tailCount = prevTokens.count - startIdx
            let compareLen = min(tailCount, nextWords.count)
            guard compareLen >= 2 else { continue }

            // Require an aligned seam at startIdx:
            // - Exact seam: prev[startIdx] == next[0] && prev[startIdx+1] == next[1]
            // - 1-word substitution seam (e.g. "It allows you" -> "And allows you"):
            //   prev[startIdx+1] == next[1] && prev[startIdx+2] == next[2]
            let exactSeamLead = prevTokens[startIdx].normalized == nextWords[0]
                && prevTokens[startIdx + 1].normalized == nextWords[1]
            let substitutionSeamLead = compareLen >= 3
                && prevTokens[startIdx + 1].normalized == nextWords[1]
                && prevTokens[startIdx + 2].normalized == nextWords[2]

            guard exactSeamLead || substitutionSeamLead else { continue }

            let prevTail = prevTokens[startIdx..<(startIdx + compareLen)].map(\.normalized)
            let nextHead = Array(nextWords[0..<compareLen])
            let lcs = longestCommonSubsequenceLength(prevTail, nextHead)
            let ratio = Double(lcs) / Double(compareLen)

            let threshold: Double = exactSeamLead ? 0.75 : 0.78
            if ratio >= threshold {
                // Favor higher precision ratio first, exact seam alignment, and longer matched tails
                let score = (ratio * 100.0) + (exactSeamLead ? 5.0 : 0.0) + Double(lcs) * 0.1
                if score > bestScore {
                    bestScore = score
                    bestStartIdx = startIdx
                }
            }
        }

        guard let splitIdx = bestStartIdx else { return nil }
        let prefixSlice = previous[..<prevTokens[splitIdx].range.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return prefixSlice.isEmpty ? nil : prefixSlice
    }

    private static func shouldCommitPreviousAsReset(
        previous: String,
        incoming: String,
        prevFirstTS: TimeInterval?,
        prevLastEndTS: TimeInterval,
        firstTS: TimeInterval?
    ) -> Bool {
        let prevWords = normalizedWords(previous)
        let nextWords = normalizedWords(incoming)
        guard !prevWords.isEmpty, !nextWords.isEmpty else { return false }

        // A. Clear forward segment timestamp jump past the end of the previous utterance
        if let firstTS, firstTS > 0 {
            if prevLastEndTS > 0, firstTS >= prevLastEndTS - 0.15 {
                return true
            }
            if let prevFirstTS, prevFirstTS > 0, firstTS > prevFirstTS + 0.85 {
                return true
            }
        }

        // B. Short 2-3 word pre-pause utterance completely replaced by disjoint new words
        if prevWords.count >= 2 && prevWords.count <= 3 && nextWords.count >= 2 {
            let prevSet = Set(prevWords)
            let nextSet = Set(nextWords)
            if prevSet.isDisjoint(with: nextSet) {
                return true
            }
        }

        // C. Severe utterance shrinkage / collapse (e.g., 18-word partial suddenly replaced by 1-3 words
        //    after a pause — happens even when SFSpeechRecognizer resets timestamps to 0 or near-0)
        if prevWords.count >= 4 {
            let droppedCount = prevWords.count - nextWords.count
            let isExactPrefixBacktrack = nextWords.count >= 3
                && zip(prevWords, nextWords).prefix(nextWords.count).allSatisfy(==)

            if droppedCount >= 3
                && Double(nextWords.count) <= Double(prevWords.count) * 0.65
                && !isExactPrefixBacktrack {
                return true
            }
        }

        // D. Disjoint replacement of comparable or greater length (check ordered LCS & content words,
        //    so shared English stop words like "I", "the", "and" never trick us into overwriting)
        if prevWords.count >= 4 && nextWords.count >= 3 {
            let lcsLen = longestCommonSubsequenceLength(prevWords, nextWords)
            let lcsRatio = Double(lcsLen) / Double(prevWords.count)

            let prevContent = contentWords(prevWords)
            let nextContent = contentWords(nextWords)
            let contentLcsRatio: Double
            if prevContent.isEmpty {
                contentLcsRatio = lcsRatio
            } else {
                let contentLcs = longestCommonSubsequenceLength(prevContent, nextContent)
                contentLcsRatio = Double(contentLcs) / Double(prevContent.count)
            }

            if lcsRatio < 0.45 && contentLcsRatio < 0.45 {
                return true
            }
        }

        return false
    }

    /// Stitches committed parts cleanly, trimming any 2+ word exact overlap at part boundaries.
    private static func joinPartsDeduplicatingBoundary(_ parts: [String]) -> String {
        var result = ""
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
                continue
            }

            let existingWords = normalizedWords(result)
            let incomingTokens = tokenizedSpans(trimmed)
            let maxOverlap = min(6, min(existingWords.count, incomingTokens.count))
            var overlapLen = 0

            if maxOverlap >= 2 {
                for len in stride(from: maxOverlap, through: 2, by: -1) {
                    let suffix = existingWords.suffix(len)
                    let prefix = incomingTokens.prefix(len).map(\.normalized)
                    if Array(suffix) == prefix {
                        overlapLen = len
                        break
                    }
                }
            }

            if overlapLen > 0 {
                if overlapLen < incomingTokens.count {
                    let remainder = trimmed[incomingTokens[overlapLen].range.lowerBound...]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !remainder.isEmpty {
                        result += " " + remainder
                    }
                }
            } else {
                result += " " + trimmed
            }
        }
        return result
    }

    private struct TokenSpan {
        let normalized: String
        let range: Range<String.Index>
    }

    private static func tokenizedSpans(_ text: String) -> [TokenSpan] {
        var spans: [TokenSpan] = []
        var tokenStart: String.Index?
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            let isWordChar = ch.isLetter || ch.isNumber || ch == "'" || ch == "’"
            if isWordChar {
                if tokenStart == nil {
                    tokenStart = idx
                }
            } else if let start = tokenStart {
                let raw = String(text[start..<idx])
                let norm = raw.lowercased().filter { $0.isLetter || $0.isNumber }
                if !norm.isEmpty {
                    spans.append(TokenSpan(normalized: norm, range: start..<idx))
                }
                tokenStart = nil
            }
            idx = text.index(after: idx)
        }
        if let start = tokenStart {
            let raw = String(text[start..<text.endIndex])
            let norm = raw.lowercased().filter { $0.isLetter || $0.isNumber }
            if !norm.isEmpty {
                spans.append(TokenSpan(normalized: norm, range: start..<text.endIndex))
            }
        }
        return spans
    }

    private static func normalizedWords(_ text: String) -> [String] {
        tokenizedSpans(text).map(\.normalized)
    }

    private static func contentWords(_ words: [String]) -> [String] {
        words.filter { !stopWords.contains($0) && $0.count > 1 }
    }

    private static func longestCommonSubsequenceLength(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let xs = a.count > 120 ? Array(a.prefix(120)) : a
        let ys = b.count > 160 ? Array(b.prefix(160)) : b

        var prev = [Int](repeating: 0, count: ys.count + 1)
        var curr = [Int](repeating: 0, count: ys.count + 1)

        for i in 1...xs.count {
            let x = xs[i - 1]
            for j in 1...ys.count {
                if x == ys[j - 1] {
                    curr[j] = prev[j - 1] + 1
                } else {
                    curr[j] = max(prev[j], curr[j - 1])
                }
            }
            swap(&prev, &curr)
            for j in 0...ys.count { curr[j] = 0 }
        }
        return prev[ys.count]
    }
}

// MARK: - Streaming SpeechAnalyzer Final/Volatile Transcript Builder

public struct StreamingSpeechBuffer: Sendable {
    public private(set) var finalizedText: String = ""
    public private(set) var volatileText: String = ""
    private var lastFinalizedEndSeconds: Double = -1

    public init() {}

    public var combinedTranscript: String {
        Self.joinChunks(finalizedText, volatileText)
    }

    public mutating func ingest(text: String, isFinal: Bool, rangeStartSeconds: Double?, rangeEndSeconds: Double?) {
        if isFinal {
            // Guard against duplicate overlapping final chunks
            if let endSec = rangeEndSeconds, endSec <= lastFinalizedEndSeconds + 0.01, !finalizedText.isEmpty {
                volatileText = ""
                return
            }
            if let endSec = rangeEndSeconds {
                lastFinalizedEndSeconds = max(lastFinalizedEndSeconds, endSec)
            }
            finalizedText = Self.joinChunks(finalizedText, text)
            volatileText = ""
        } else {
            volatileText = text
        }
    }

    public mutating func reset() {
        finalizedText = ""
        volatileText = ""
        lastFinalizedEndSeconds = -1
    }

    private static func joinChunks(_ lhs: String, _ rhs: String) -> String {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        if let firstChar = b.first, ".,!?;:)]}".contains(firstChar) {
            return a + b
        }
        return a + " " + b
    }
}

// MARK: - Audio Capture Bridges

private final class PCMBufferConverter: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let targetFormat: AVAudioFormat

    init?(sourceFormat: AVAudioFormat, targetFormat: AVAudioFormat) {
        self.targetFormat = targetFormat
        if sourceFormat == targetFormat {
            self.converter = nil
        } else {
            guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
                return nil
            }
            self.converter = converter
        }
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else {
            return Self.copyPCMBuffer(buffer)
        }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outputCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            return nil
        }
        var error: NSError?
        var providedInput = false
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if providedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            providedInput = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, status != .error, outputBuffer.frameLength > 0 else {
            return nil
        }
        return outputBuffer
    }

    static func copyPCMBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        copy.frameLength = buffer.frameLength
        let channelCount = Int(buffer.format.channelCount)
        let frameLength = Int(buffer.frameLength)
        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            for ch in 0..<channelCount {
                dst[ch].update(from: src[ch], count: frameLength)
            }
            return copy
        }
        if let src = buffer.int16ChannelData, let dst = copy.int16ChannelData {
            for ch in 0..<channelCount {
                dst[ch].update(from: src[ch], count: frameLength)
            }
            return copy
        }
        return nil
    }
}

private final class AnalyzerAudioTapBridge: @unchecked Sendable {
    private let converter: PCMBufferConverter
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private let onLevel: @Sendable (Float) -> Void

    init(
        converter: PCMBufferConverter,
        inputContinuation: AsyncStream<AnalyzerInput>.Continuation,
        onLevel: @escaping @Sendable (Float) -> Void
    ) {
        self.converter = converter
        self.inputContinuation = inputContinuation
        self.onLevel = onLevel
    }

    func process(buffer: AVAudioPCMBuffer) {
        if let converted = converter.convert(buffer) {
            inputContinuation.yield(AnalyzerInput(buffer: converted))
        }
        onLevel(Self.computeNormalizedLevel(buffer))
    }

    static func computeNormalizedLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }

        var sumSquares: Float = 0
        for i in 0..<frameLength {
            let sample = channelData[i]
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(frameLength))
        let decibels = 20 * log10(max(rms, 0.000_01))
        return max(0, min(1, (decibels + 52) / 42))
    }
}

private final class LegacyAudioTapBridge: @unchecked Sendable {
    private struct State {
        var request: SFSpeechAudioBufferRecognitionRequest?
        var pendingBuffers: [AVAudioPCMBuffer] = []
        var bufferingPaused = false
    }

    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())
    private let onLevel: @Sendable (Float) -> Void
    private let maxPendingBuffers = 24

    init(
        initialRequest: SFSpeechAudioBufferRecognitionRequest,
        onLevel: @escaping @Sendable (Float) -> Void
    ) {
        self.stateLock.withLock { $0.request = initialRequest }
        self.onLevel = onLevel
    }

    func beginBufferingForRollover() {
        stateLock.withLock { state in
            state.request = nil
            state.bufferingPaused = true
        }
    }

    func updateRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        let flushedBuffers: [AVAudioPCMBuffer] = stateLock.withLock { state in
            state.request = request
            state.bufferingPaused = false
            let pending = state.pendingBuffers
            state.pendingBuffers.removeAll(keepingCapacity: false)
            return pending
        }

        if let request {
            for buffer in flushedBuffers {
                request.append(buffer)
            }
        }
    }

    func process(buffer: AVAudioPCMBuffer) {
        let activeRequest: SFSpeechAudioBufferRecognitionRequest? = stateLock.withLock { state in
            if let req = state.request {
                return req
            }
            if state.bufferingPaused, let copy = PCMBufferConverter.copyPCMBuffer(buffer) {
                state.pendingBuffers.append(copy)
                if state.pendingBuffers.count > maxPendingBuffers {
                    state.pendingBuffers.removeFirst(state.pendingBuffers.count - maxPendingBuffers)
                }
            }
            return nil
        }

        activeRequest?.append(buffer)
        onLevel(AnalyzerAudioTapBridge.computeNormalizedLevel(buffer))
    }
}

private struct RecognitionCallbackPayload: Sendable {
    let taskToken: UUID
    let transcript: String?
    let firstSegmentTimestamp: TimeInterval?
    let lastSegmentEndTimestamp: TimeInterval?
    let isFinal: Bool
    let hasError: Bool
}

// MARK: - SpeechDictationService

@Observable
@MainActor
public final class SpeechDictationService {
    public private(set) var isRecording = false
    public private(set) var isFinalizing = false
    public private(set) var liveTranscript = ""
    public private(set) var audioLevel: Float = 0
    public private(set) var statusError: String?
    public private(set) var isUsingOnDeviceRecognition = true

    private enum ActiveEngine {
        case none
        case speechAnalyzer
        case legacyRecognizer
    }

    private var activeEngine: ActiveEngine = .none
    private let preferredLocale: Locale
    private let legacySpeechRecognizer: SFSpeechRecognizer?
    private let audioEngine = AVAudioEngine()
    private var sessionToken = UUID()

    // Modern iOS 26/27 SpeechAnalyzer + SpeechTranscriber state
    private var resolvedAnalyzerLocale: Locale?
    private var isAnalyzerAssetInstalled = false
    private var assetPrepTask: Task<Void, Never>?
    private var speechAnalyzer: SpeechAnalyzer?
    private var analyzerInputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerResultsTask: Task<Void, Never>?
    private var streamingBuffer = StreamingSpeechBuffer()

    // Hardened SFSpeechRecognizer fallback state (strict FIFO event stream)
    private var legacyAudioTapBridge: LegacyAudioTapBridge?
    private var legacyRecognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var legacyRecognitionTask: SFSpeechRecognitionTask?
    private var legacyEventContinuation: AsyncStream<RecognitionCallbackPayload>.Continuation?
    private var legacyEventConsumerTask: Task<Void, Never>?
    private var legacyAccumulator = DictationTranscriptAccumulator()
    private var legacyFinalResultContinuation: CheckedContinuation<String, Never>?
    private var legacyFinalizeTimeoutTask: Task<Void, Never>?
    private var legacyRestartTask: Task<Void, Never>?
    private var legacyActiveTaskToken = UUID()
    private var legacyMidHoldRestartCount = 0

    public init(locale: Locale = .current) {
        self.preferredLocale = locale
        if let recognizer = SFSpeechRecognizer(locale: locale) {
            self.legacySpeechRecognizer = recognizer
        } else {
            self.legacySpeechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        }
    }

    public var supportsOnDeviceRecognition: Bool {
        isAnalyzerAssetInstalled || (legacySpeechRecognizer?.supportsOnDeviceRecognition ?? false)
    }

    /// Pre-checks and installs Apple's on-device SpeechTranscriber model in the background on app launch
    /// so long uninterrupted dictations use SpeechAnalyzer with zero mid-utterance resets.
    public func prepareEngine() {
        guard assetPrepTask == nil else { return }
        assetPrepTask = Task { [weak self] in
            await self?.prepareSpeechAnalyzerAsset()
        }
    }

    public func requestPermissions() async -> Bool {
        statusError = nil

        let speechStatus = await Self.requestSpeechAuthorization()
        guard speechStatus == .authorized else {
            statusError = "Enable Speech Recognition in Settings to dictate."
            return false
        }

        let micGranted = await AVAudioApplication.requestRecordPermission()
        guard micGranted else {
            statusError = "Enable Microphone access in Settings to dictate."
            return false
        }

        return true
    }

    public func startDictation() async -> Bool {
        guard !isRecording && !isFinalizing else { return false }

        let granted = await requestPermissions()
        guard granted else { return false }

        teardownAllEngines()
        statusError = nil
        liveTranscript = ""
        audioLevel = 0

        let currentSessionToken = UUID()
        sessionToken = currentSessionToken

        // Prefer iOS 26/27 SpeechAnalyzer + SpeechTranscriber whenever its on-device model is installed
        if await refreshAnalyzerAvailability(), let locale = resolvedAnalyzerLocale {
            if await startSpeechAnalyzerDictation(locale: locale, sessionToken: currentSessionToken) {
                return true
            }
            // Fall through cleanly to hardened SFSpeechRecognizer if SpeechAnalyzer fails to initialize
            teardownAllEngines()
            sessionToken = currentSessionToken
        }

        return startLegacyDictation(sessionToken: currentSessionToken)
    }

    public func stopDictation() async -> String {
        guard isRecording else { return "" }

        let stoppingSessionToken = sessionToken
        isRecording = false
        isFinalizing = true
        audioLevel = 0

        // Brief grace window so the final trailing syllable spoken right as the finger lifts isn't clipped
        try? await Task.sleep(for: .milliseconds(150))
        guard sessionToken == stoppingSessionToken else { return "" }

        let result: String
        switch activeEngine {
        case .speechAnalyzer:
            result = await stopSpeechAnalyzerDictation()
        case .legacyRecognizer:
            result = await stopLegacyDictation()
        case .none:
            result = ""
        }

        teardownAllEngines()
        isFinalizing = false
        liveTranscript = ""
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func cancelDictation() {
        sessionToken = UUID()
        legacyActiveTaskToken = UUID()
        legacyFinalizeTimeoutTask?.cancel()
        legacyFinalizeTimeoutTask = nil
        legacyRestartTask?.cancel()
        legacyRestartTask = nil

        if let continuation = legacyFinalResultContinuation {
            legacyFinalResultContinuation = nil
            continuation.resume(returning: "")
        }

        let analyzerToCancel = speechAnalyzer
        teardownAllEngines()
        if let analyzerToCancel {
            Task {
                await analyzerToCancel.cancelAndFinishNow()
            }
        }

        isRecording = false
        isFinalizing = false
        audioLevel = 0
        liveTranscript = ""
    }

    // MARK: - Engine 1: Modern iOS 26/27 SpeechAnalyzer + SpeechTranscriber

    private func prepareSpeechAnalyzerAsset() async {
        guard SpeechTranscriber.isAvailable else { return }

        let locale = await Self.resolveTranscriberLocale(preferred: preferredLocale)
        guard let locale else { return }
        resolvedAnalyzerLocale = locale

        let probe = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let status = await AssetInventory.status(forModules: [probe])
        if status == .installed {
            isAnalyzerAssetInstalled = true
            return
        }
        guard status == .supported || status == .downloading else { return }

        _ = try? await AssetInventory.reserve(locale: locale)
        if let request = try? await AssetInventory.assetInstallationRequest(supporting: [probe]) {
            try? await request.downloadAndInstall()
        }

        let updatedStatus = await AssetInventory.status(forModules: [probe])
        isAnalyzerAssetInstalled = (updatedStatus == .installed)
    }

    private func refreshAnalyzerAvailability() async -> Bool {
        guard SpeechTranscriber.isAvailable else { return false }
        if isAnalyzerAssetInstalled && resolvedAnalyzerLocale != nil {
            return true
        }
        let locale = if let existing = resolvedAnalyzerLocale {
            existing
        } else {
            await Self.resolveTranscriberLocale(preferred: preferredLocale)
        }
        guard let locale else { return false }
        resolvedAnalyzerLocale = locale

        let probe = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let status = await AssetInventory.status(forModules: [probe])
        isAnalyzerAssetInstalled = (status == .installed)
        if status == .supported {
            // Kick off background installation for next dictation if not already running
            prepareEngine()
        }
        return isAnalyzerAssetInstalled
    }

    private func startSpeechAnalyzerDictation(locale: Locale, sessionToken: UUID) async -> Bool {
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .duckOthers]
            )
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
            audioEngine.reset()

            let inputNode = audioEngine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
                statusError = "Microphone input is unavailable."
                return false
            }

            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber],
                considering: recordingFormat
            ),
            let converter = PCMBufferConverter(sourceFormat: recordingFormat, targetFormat: targetFormat) else {
                return false
            }

            streamingBuffer.reset()
            let (inputStream, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream(
                bufferingPolicy: .bufferingNewest(128)
            )
            self.analyzerInputContinuation = inputContinuation

            // Start capturing audio immediately into the stream buffer before prepareToAnalyze
            // so the very first spoken syllables on finger-down are never clipped.
            let bridge = AnalyzerAudioTapBridge(
                converter: converter,
                inputContinuation: inputContinuation
            ) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == sessionToken, self.isRecording else { return }
                    self.audioLevel = (self.audioLevel * 0.55) + (level * 0.45)
                }
            }

            Self.installAnalyzerAudioTap(on: inputNode, format: recordingFormat, bridge: bridge)
            audioEngine.prepare()
            try audioEngine.start()

            let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
            let analyzer = SpeechAnalyzer(modules: [transcriber], options: options)
            try await analyzer.prepareToAnalyze(in: targetFormat)

            guard self.sessionToken == sessionToken else {
                await analyzer.cancelAndFinishNow()
                return false
            }

            self.speechAnalyzer = analyzer
            self.isUsingOnDeviceRecognition = true
            self.activeEngine = .speechAnalyzer

            analyzerResultsTask = Task { @MainActor [weak self] in
                do {
                    for try await result in transcriber.results {
                        guard let self, self.sessionToken == sessionToken else { break }
                        let chunk = String(result.text.characters)
                        let startSec = result.range.start.isNumeric ? result.range.start.seconds : nil
                        let endSec = result.range.end.isNumeric ? result.range.end.seconds : nil
                        self.streamingBuffer.ingest(
                            text: chunk,
                            isFinal: result.isFinal,
                            rangeStartSeconds: startSec,
                            rangeEndSeconds: endSec
                        )
                        self.liveTranscript = self.streamingBuffer.combinedTranscript
                    }
                } catch {
                    // Stream finished or cancelled
                }
            }

            try await analyzer.start(inputSequence: inputStream)
            isRecording = true
            return true
        } catch {
            return false
        }
    }

    private func stopSpeechAnalyzerDictation() async -> String {
        stopAudioInput()
        analyzerInputContinuation?.finish()
        analyzerInputContinuation = nil

        if let analyzer = speechAnalyzer {
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
        }

        if let resultsTask = analyzerResultsTask {
            // Wait up to 900ms for the final results stream to drain cleanly
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await resultsTask.value }
                group.addTask { try? await Task.sleep(for: .milliseconds(900)) }
                await group.next()
                group.cancelAll()
            }
        }

        let transcript = streamingBuffer.combinedTranscript
        streamingBuffer.reset()
        return transcript
    }

    // MARK: - Engine 2: Hardened On-Device SFSpeechRecognizer Fallback (strict FIFO queue)

    private func startLegacyDictation(sessionToken: UUID) -> Bool {
        guard let recognizer = legacySpeechRecognizer, recognizer.isAvailable else {
            statusError = "On-device speech recognizer is currently unavailable."
            return false
        }

        legacyAccumulator.reset()
        legacyMidHoldRestartCount = 0

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .duckOthers]
            )
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
            audioEngine.reset()

            let inputNode = audioEngine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
                statusError = "Microphone input is unavailable."
                teardownAllEngines()
                return false
            }

            let (eventStream, eventContinuation) = AsyncStream<RecognitionCallbackPayload>.makeStream()
            self.legacyEventContinuation = eventContinuation
            self.legacyEventConsumerTask = Task { @MainActor [weak self] in
                for await payload in eventStream {
                    guard let self, self.sessionToken == sessionToken else { break }
                    self.handleLegacyRecognitionPayload(payload, sessionToken: sessionToken)
                }
            }

            let initialRequest = makeLegacyRecognitionRequest(for: recognizer)
            let bridge = LegacyAudioTapBridge(initialRequest: initialRequest) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == sessionToken, self.isRecording else { return }
                    self.audioLevel = (self.audioLevel * 0.55) + (level * 0.45)
                }
            }
            self.legacyAudioTapBridge = bridge

            Self.installLegacyAudioTap(on: inputNode, format: recordingFormat, bridge: bridge)

            audioEngine.prepare()
            try audioEngine.start()

            activeEngine = .legacyRecognizer
            isRecording = true
            startLegacyRecognitionSegment(
                recognizer: recognizer,
                request: initialRequest,
                eventContinuation: eventContinuation
            )
            return true
        } catch {
            statusError = "Couldn't start dictation: \(error.localizedDescription)"
            teardownAllEngines()
            return false
        }
    }

    private func stopLegacyDictation() async -> String {
        legacyRestartTask?.cancel()
        legacyRestartTask = nil

        stopAudioInput()
        legacyRecognitionRequest?.endAudio()

        let finalText = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            self.legacyFinalResultContinuation = continuation
            self.legacyFinalizeTimeoutTask?.cancel()
            self.legacyFinalizeTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(750))
                self?.completeLegacyFinalizationIfWaiting()
            }
        }

        legacyAccumulator.reset()
        return finalText
    }

    private func makeLegacyRecognitionRequest(for recognizer: SFSpeechRecognizer) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
            isUsingOnDeviceRecognition = true
        } else {
            request.requiresOnDeviceRecognition = false
            isUsingOnDeviceRecognition = false
        }
        return request
    }

    private func startLegacyRecognitionSegment(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        eventContinuation: AsyncStream<RecognitionCallbackPayload>.Continuation
    ) {
        let taskToken = UUID()
        legacyActiveTaskToken = taskToken
        legacyRecognitionRequest = request
        legacyAudioTapBridge?.updateRequest(request)

        legacyRecognitionTask = Self.startLegacyRecognitionTask(
            recognizer: recognizer,
            request: request,
            taskToken: taskToken,
            eventContinuation: eventContinuation
        )
    }

    private func handleLegacyRecognitionPayload(
        _ payload: RecognitionCallbackPayload,
        sessionToken: UUID
    ) {
        guard self.sessionToken == sessionToken, self.legacyActiveTaskToken == payload.taskToken else { return }

        if let transcript = payload.transcript, !transcript.isEmpty {
            legacyAccumulator.ingest(
                transcript: transcript,
                firstSegmentTimestamp: payload.firstSegmentTimestamp,
                lastSegmentEndTimestamp: payload.lastSegmentEndTimestamp
            )
            liveTranscript = legacyAccumulator.fullTranscript
        }

        if payload.isFinal || payload.hasError {
            if isRecording {
                legacyAccumulator.commitCurrent()
                liveTranscript = legacyAccumulator.fullTranscript
                scheduleLegacyMidHoldContinuation(sessionToken: sessionToken, afterError: payload.hasError)
            } else {
                completeLegacyFinalizationIfWaiting()
            }
        }
    }

    private func scheduleLegacyMidHoldContinuation(sessionToken: UUID, afterError: Bool) {
        guard isRecording, self.sessionToken == sessionToken else { return }
        guard legacyMidHoldRestartCount < 24 else { return }
        legacyMidHoldRestartCount += 1

        let oldRequest = legacyRecognitionRequest
        let oldTask = legacyRecognitionTask
        legacyRecognitionRequest = nil
        legacyRecognitionTask = nil

        legacyAudioTapBridge?.beginBufferingForRollover()
        oldRequest?.endAudio()
        oldTask?.cancel()

        if !afterError,
           let recognizer = legacySpeechRecognizer,
           recognizer.isAvailable,
           let eventContinuation = legacyEventContinuation {
            let nextRequest = makeLegacyRecognitionRequest(for: recognizer)
            startLegacyRecognitionSegment(
                recognizer: recognizer,
                request: nextRequest,
                eventContinuation: eventContinuation
            )
            return
        }

        legacyRestartTask?.cancel()
        legacyRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self,
                  !Task.isCancelled,
                  self.isRecording,
                  self.sessionToken == sessionToken,
                  let recognizer = self.legacySpeechRecognizer,
                  recognizer.isAvailable,
                  let eventContinuation = self.legacyEventContinuation else { return }

            let nextRequest = self.makeLegacyRecognitionRequest(for: recognizer)
            self.startLegacyRecognitionSegment(
                recognizer: recognizer,
                request: nextRequest,
                eventContinuation: eventContinuation
            )
        }
    }

    private func completeLegacyFinalizationIfWaiting() {
        legacyFinalizeTimeoutTask?.cancel()
        legacyFinalizeTimeoutTask = nil

        guard let continuation = legacyFinalResultContinuation else { return }
        legacyFinalResultContinuation = nil
        legacyAccumulator.commitCurrent()
        continuation.resume(returning: legacyAccumulator.fullTranscript)
    }

    // MARK: - Shared Audio & Teardown

    private func stopAudioInput() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func teardownAllEngines() {
        stopAudioInput()

        // SpeechAnalyzer teardown
        analyzerInputContinuation?.finish()
        analyzerInputContinuation = nil
        analyzerResultsTask?.cancel()
        analyzerResultsTask = nil
        speechAnalyzer = nil
        streamingBuffer.reset()

        // Legacy SFSpeechRecognizer teardown
        legacyAudioTapBridge?.updateRequest(nil)
        legacyAudioTapBridge = nil
        legacyRecognitionRequest?.endAudio()
        legacyRecognitionRequest = nil
        legacyRecognitionTask?.cancel()
        legacyRecognitionTask = nil
        legacyEventContinuation?.finish()
        legacyEventContinuation = nil
        legacyEventConsumerTask?.cancel()
        legacyEventConsumerTask = nil
        legacyAccumulator.reset()

        activeEngine = .none
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Nonisolated Helpers (prevent Swift 6 @MainActor assertion traps on background/audio threads)

    nonisolated private static func resolveTranscriberLocale(preferred: Locale) async -> Locale? {
        if let matched = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) {
            return matched
        }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
    }

    nonisolated private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated private static func installAnalyzerAudioTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        bridge: AnalyzerAudioTapBridge
    ) {
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            bridge.process(buffer: buffer)
        }
    }

    nonisolated private static func installLegacyAudioTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        bridge: LegacyAudioTapBridge
    ) {
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            bridge.process(buffer: buffer)
        }
    }

    nonisolated private static func startLegacyRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        taskToken: UUID,
        eventContinuation: AsyncStream<RecognitionCallbackPayload>.Continuation
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let transcription = result?.bestTranscription
            let segments = transcription?.segments ?? []
            let firstTS = segments.first?.timestamp
            let lastEndTS = segments.last.map { $0.timestamp + $0.duration }

            let payload = RecognitionCallbackPayload(
                taskToken: taskToken,
                transcript: transcription?.formattedString,
                firstSegmentTimestamp: firstTS,
                lastSegmentEndTimestamp: lastEndTS,
                isFinal: result?.isFinal ?? false,
                hasError: error != nil
            )
            eventContinuation.yield(payload)
        }
    }
}
