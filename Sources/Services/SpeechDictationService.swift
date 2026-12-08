@preconcurrency import AVFoundation
import Foundation
import Observation
import os
@preconcurrency import Speech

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
            // 1. Check if the recognizer dropped the beginning and only returned a tail/suffix of currentPart
            //    (common after mid-hold pauses or on finalization). Preserve the leading prefix without duplicating.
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
    /// (meaning the recognizer truncated the first part of `previous` and kept/extended only the second half).
    /// Returns the raw leading prefix of `previous` to commit, or `nil` if not a suffix truncation.
    private static func extractPrefixBeforeSuffixMatch(previous: String, incoming: String) -> String? {
        let prevTokens = tokenizedSpans(previous)
        let nextWords = normalizedWords(incoming)

        guard prevTokens.count >= 5, nextWords.count >= 2 else { return nil }

        // If incoming still starts from the very beginning of previous, it's NOT a dropped-prefix suffix match.
        let leadCheckCount = min(2, min(prevTokens.count, nextWords.count))
        if (0..<leadCheckCount).allSatisfy({ prevTokens[$0].normalized == nextWords[$0] }) {
            return nil
        }

        // Look for the earliest position k >= 2 in previous where the remaining tail of previous
        // aligns with the beginning of incoming (allowing minor trailing word edits).
        let maxStart = prevTokens.count - 2
        guard maxStart >= 2 else { return nil }

        for startIdx in 2...maxStart {
            let tailCount = prevTokens.count - startIdx
            let compareLen = min(tailCount, nextWords.count)
            guard compareLen >= 2 else { continue }

            // Require the first 2 words at startIdx to match the start of incoming cleanly
            guard prevTokens[startIdx].normalized == nextWords[0],
                  prevTokens[startIdx + 1].normalized == nextWords[1] else {
                continue
            }

            // Verify high ordered match across the overlapping tail
            let prevTail = prevTokens[startIdx..<(startIdx + compareLen)].map(\.normalized)
            let nextHead = Array(nextWords[0..<compareLen])
            let lcs = longestCommonSubsequenceLength(prevTail, nextHead)
            let ratio = Double(lcs) / Double(compareLen)
            if ratio >= 0.75 {
                let prefixSlice = previous[..<prevTokens[startIdx].range.lowerBound]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return prefixSlice.isEmpty ? nil : prefixSlice
            }
        }

        return nil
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

        // B. Severe utterance shrinkage / collapse (e.g., 18-word partial suddenly replaced by 1-3 words
        //    after a pause — happens even when SFSpeechRecognizer resets timestamps to 0 or near-0!)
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

        // C. Disjoint replacement of comparable or greater length (check ordered LCS & content words,
        //    so shared English stop words like "I", "the", "and" never trick us into overwriting!)
        if prevWords.count >= 4 && nextWords.count >= 3 {
            // If incoming starts with an exact 2-word anchor from the start of previous, check ordered preservation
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

            // A genuine progressive update preserves >= 50% of previous words in order.
            // A fresh post-pause utterance loses the previous sentence's ordered sequence.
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
        // Cap DP size to stay fast even on very long dictations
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

private final class AudioTapBridge: @unchecked Sendable {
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

    /// Temporarily buffers incoming PCM frames while a continuation recognition request spins up,
    /// so zero milliseconds of speech are lost across a mid-hold task rollover.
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
            if state.bufferingPaused, let copy = Self.copyPCMBuffer(buffer) {
                state.pendingBuffers.append(copy)
                if state.pendingBuffers.count > maxPendingBuffers {
                    state.pendingBuffers.removeFirst(state.pendingBuffers.count - maxPendingBuffers)
                }
            }
            return nil
        }

        activeRequest?.append(buffer)

        guard let channelData = buffer.floatChannelData?[0] else { return }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }

        var sumSquares: Float = 0
        for i in 0..<frameLength {
            let sample = channelData[i]
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(frameLength))
        let decibels = 20 * log10(max(rms, 0.000_01))
        let normalized = max(0, min(1, (decibels + 52) / 42))
        onLevel(normalized)
    }

    private static func copyPCMBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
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

private struct RecognitionCallbackPayload: Sendable {
    let transcript: String?
    let firstSegmentTimestamp: TimeInterval?
    let lastSegmentEndTimestamp: TimeInterval?
    let isFinal: Bool
    let hasError: Bool
}

@Observable
@MainActor
public final class SpeechDictationService {
    public private(set) var isRecording = false
    public private(set) var isFinalizing = false
    public private(set) var liveTranscript = ""
    public private(set) var audioLevel: Float = 0
    public private(set) var statusError: String?
    public private(set) var isUsingOnDeviceRecognition = true

    private let speechRecognizer: SFSpeechRecognizer?
    private let audioEngine = AVAudioEngine()
    private var audioTapBridge: AudioTapBridge?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var accumulator = DictationTranscriptAccumulator()
    private var finalResultContinuation: CheckedContinuation<String, Never>?
    private var finalizeTimeoutTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var sessionToken = UUID()
    private var activeTaskToken = UUID()
    private var midHoldRestartCount = 0

    public init(locale: Locale = .current) {
        if let recognizer = SFSpeechRecognizer(locale: locale) {
            self.speechRecognizer = recognizer
        } else {
            self.speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        }
    }

    public var supportsOnDeviceRecognition: Bool {
        speechRecognizer?.supportsOnDeviceRecognition ?? false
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

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            statusError = "On-device speech recognizer is currently unavailable."
            return false
        }

        teardownAudioAndTask()
        statusError = nil
        accumulator.reset()
        liveTranscript = ""
        audioLevel = 0
        midHoldRestartCount = 0

        let currentSessionToken = UUID()
        sessionToken = currentSessionToken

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
                teardownAudioAndTask()
                return false
            }

            let initialRequest = makeRecognitionRequest(for: recognizer)
            let bridge = AudioTapBridge(initialRequest: initialRequest) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == currentSessionToken, self.isRecording else { return }
                    self.audioLevel = (self.audioLevel * 0.55) + (level * 0.45)
                }
            }
            self.audioTapBridge = bridge

            Self.installAudioTap(on: inputNode, format: recordingFormat, bridge: bridge)

            audioEngine.prepare()
            try audioEngine.start()

            isRecording = true
            startRecognitionSegment(
                recognizer: recognizer,
                request: initialRequest,
                sessionToken: currentSessionToken
            )
            return true
        } catch {
            statusError = "Couldn't start dictation: \(error.localizedDescription)"
            teardownAudioAndTask()
            return false
        }
    }

    public func stopDictation() async -> String {
        guard isRecording else { return "" }

        let stoppingSessionToken = sessionToken
        isRecording = false
        isFinalizing = true
        audioLevel = 0
        restartTask?.cancel()
        restartTask = nil

        // Brief grace window so the final trailing syllable spoken right as the finger lifts isn't clipped
        try? await Task.sleep(for: .milliseconds(120))
        guard sessionToken == stoppingSessionToken else { return "" }

        stopAudioInput()
        recognitionRequest?.endAudio()

        let finalText = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            self.finalResultContinuation = continuation
            self.finalizeTimeoutTask?.cancel()
            self.finalizeTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(750))
                self?.completeFinalizationIfWaiting()
            }
        }

        teardownAudioAndTask()
        isFinalizing = false

        let cleaned = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        accumulator.reset()
        liveTranscript = ""
        return cleaned
    }

    public func cancelDictation() {
        sessionToken = UUID()
        activeTaskToken = UUID()
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        restartTask?.cancel()
        restartTask = nil

        if let continuation = finalResultContinuation {
            finalResultContinuation = nil
            continuation.resume(returning: "")
        }

        teardownAudioAndTask()
        isRecording = false
        isFinalizing = false
        audioLevel = 0
        accumulator.reset()
        liveTranscript = ""
    }

    private func makeRecognitionRequest(for recognizer: SFSpeechRecognizer) -> SFSpeechAudioBufferRecognitionRequest {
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

    private func startRecognitionSegment(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        sessionToken: UUID
    ) {
        let taskToken = UUID()
        activeTaskToken = taskToken
        recognitionRequest = request
        audioTapBridge?.updateRequest(request)

        recognitionTask = Self.startRecognitionTask(recognizer: recognizer, request: request) { [weak self] payload in
            Task { @MainActor [weak self] in
                self?.handleRecognitionPayload(
                    payload,
                    sessionToken: sessionToken,
                    taskToken: taskToken
                )
            }
        }
    }

    private func handleRecognitionPayload(
        _ payload: RecognitionCallbackPayload,
        sessionToken: UUID,
        taskToken: UUID
    ) {
        guard self.sessionToken == sessionToken, self.activeTaskToken == taskToken else { return }

        if let transcript = payload.transcript, !transcript.isEmpty {
            accumulator.ingest(
                transcript: transcript,
                firstSegmentTimestamp: payload.firstSegmentTimestamp,
                lastSegmentEndTimestamp: payload.lastSegmentEndTimestamp
            )
            liveTranscript = accumulator.fullTranscript
        }

        if payload.isFinal || payload.hasError {
            if isRecording {
                // User is still holding the button after a pause — commit spoken text and roll over cleanly
                accumulator.commitCurrent()
                liveTranscript = accumulator.fullTranscript
                scheduleMidHoldContinuation(sessionToken: sessionToken, afterError: payload.hasError)
            } else {
                completeFinalizationIfWaiting()
            }
        }
    }

    private func scheduleMidHoldContinuation(sessionToken: UUID, afterError: Bool) {
        guard isRecording, self.sessionToken == sessionToken else { return }
        guard midHoldRestartCount < 24 else { return }
        midHoldRestartCount += 1

        let oldRequest = recognitionRequest
        let oldTask = recognitionTask
        recognitionRequest = nil
        recognitionTask = nil

        // Immediately buffer incoming audio so zero speech is lost while rolling over
        audioTapBridge?.beginBufferingForRollover()
        oldRequest?.endAudio()
        oldTask?.cancel()

        if !afterError, let recognizer = speechRecognizer, recognizer.isAvailable {
            // Immediate 0ms rollover on clean pause finalization
            let nextRequest = makeRecognitionRequest(for: recognizer)
            startRecognitionSegment(
                recognizer: recognizer,
                request: nextRequest,
                sessionToken: sessionToken
            )
            return
        }

        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self,
                  !Task.isCancelled,
                  self.isRecording,
                  self.sessionToken == sessionToken,
                  let recognizer = self.speechRecognizer,
                  recognizer.isAvailable else { return }

            let nextRequest = self.makeRecognitionRequest(for: recognizer)
            self.startRecognitionSegment(
                recognizer: recognizer,
                request: nextRequest,
                sessionToken: sessionToken
            )
        }
    }

    private func completeFinalizationIfWaiting() {
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil

        guard let continuation = finalResultContinuation else { return }
        finalResultContinuation = nil
        accumulator.commitCurrent()
        continuation.resume(returning: accumulator.fullTranscript)
    }

    private func stopAudioInput() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func teardownAudioAndTask() {
        stopAudioInput()
        audioTapBridge?.updateRequest(nil)
        audioTapBridge = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated private static func installAudioTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        bridge: AudioTapBridge
    ) {
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            bridge.process(buffer: buffer)
        }
    }

    nonisolated private static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onEvent: @escaping @Sendable (RecognitionCallbackPayload) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let transcription = result?.bestTranscription
            let segments = transcription?.segments ?? []
            let firstTS = segments.first?.timestamp
            let lastEndTS = segments.last.map { $0.timestamp + $0.duration }

            let payload = RecognitionCallbackPayload(
                transcript: transcription?.formattedString,
                firstSegmentTimestamp: firstTS,
                lastSegmentEndTimestamp: lastEndTS,
                isFinal: result?.isFinal ?? false,
                hasError: error != nil
            )
            onEvent(payload)
        }
    }
}
