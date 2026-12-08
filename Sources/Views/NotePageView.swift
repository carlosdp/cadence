import ObjectiveC
import SwiftUI
import UniformTypeIdentifiers

private final class DragSessionDeallocToken: Sendable {
    private let onDeinit: @Sendable () -> Void

    init(_ onDeinit: @escaping @Sendable () -> Void) {
        self.onDeinit = onDeinit
    }

    deinit {
        onDeinit()
    }
}

private enum DragTokenAssociation {
    nonisolated(unsafe) static var key: UInt8 = 0

    static func makeTrackedProvider(
        blockID: UUID,
        onSessionEnded: @escaping @Sendable () -> Void
    ) -> NSItemProvider {
        let provider = NSItemProvider(object: blockID.uuidString as NSString)
        let token = DragSessionDeallocToken(onSessionEnded)
        objc_setAssociatedObject(provider, &key, token, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return provider
    }
}

private extension View {
    @ViewBuilder
    func onDragEndCleanup(_ cleanup: @escaping @MainActor () -> Void) -> some View {
        if #available(iOS 27.0, *) {
            self.onDragSessionUpdated { session in
                switch session.phase {
                case .ending, .ended, .dataTransferCompleted:
                    Task { @MainActor in
                        cleanup()
                    }
                case .initial, .active:
                    break
                @unknown default:
                    break
                }
            }
        } else {
            self
        }
    }
}

struct BlockReorderDropDelegate: DropDelegate {
    let targetBlock: SentenceBlock
    let noteID: UUID
    let store: NotesStore
    @Binding var draggingBlockID: UUID?

    func dropEntered(info: DropInfo) {
        guard let sourceID = draggingBlockID, sourceID != targetBlock.id else { return }
        withAnimation(.snappy(duration: 0.22)) {
            if store.moveBlock(in: noteID, from: sourceID, to: targetBlock.id) {
                Haptics.selection()
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingBlockID = nil
        return true
    }
}

struct DragSessionCleanupDropDelegate: DropDelegate {
    @Binding var draggingBlockID: UUID?

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingBlockID = nil
        return true
    }
}

struct NotePageView: View {
    let note: NoteDocument
    let isExpandedDuo: Bool
    let focusedBlockID: UUID?
    let blockFocusNamespace: Namespace.ID
    let showCopiedToast: Bool
    let store: NotesStore
    let speechService: SpeechDictationService
    let llmService: LocalLLMService
    let onSelectBlock: (UUID) -> Void
    let onBlockDeleted: (SentenceBlock, Int) -> Void

    @State private var draggingBlockID: UUID?
    @State private var activeDragToken = UUID()
    @State private var isHoldingPageMic = false
    @State private var activePressID = UUID()
    @State private var errorToast: String?
    @State private var isEditingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let maxContentWidth: CGFloat = isExpandedDuo ? 680 : .infinity

            ZStack {
                CadenceTheme.pageBackground
                    .ignoresSafeArea()

                // Scrollable blank page canvas
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if !note.blocks.isEmpty {
                                noteHeader
                                    .padding(.horizontal, 14)
                                    .padding(.top, isExpandedDuo ? 28 : 10)
                                    .padding(.bottom, 14)
                            }

                            if note.blocks.isEmpty {
                                emptyPageCanvas(availableHeight: max(300, geometry.size.height - 140))
                            } else {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(Array(note.blocks.enumerated()), id: \.element.id) { index, block in
                                        VStack(spacing: 0) {
                                            SentenceBlockView(
                                                block: block,
                                                isExpandedDuo: isExpandedDuo,
                                                isProcessing: store.isProcessing(blockID: block.id),
                                                isBeingDragged: draggingBlockID == block.id,
                                                isFocused: focusedBlockID == block.id,
                                                blockFocusNamespace: blockFocusNamespace,
                                                onTap: {
                                                    draggingBlockID = nil
                                                    onSelectBlock(block.id)
                                                }
                                            )
                                            .onDrag {
                                                let token = UUID()
                                                activeDragToken = token
                                                draggingBlockID = block.id
                                                Haptics.impact(.light)
                                                return DragTokenAssociation.makeTrackedProvider(blockID: block.id) {
                                                    Task { @MainActor in
                                                        if activeDragToken == token {
                                                            draggingBlockID = nil
                                                        }
                                                    }
                                                }
                                            } preview: {
                                                DraggedBlockPreview(block: block, isExpandedDuo: isExpandedDuo)
                                            }
                                            .onDragEndCleanup {
                                                draggingBlockID = nil
                                            }

                                            if index < note.blocks.count - 1 {
                                                DashedBlockDivider()
                                                    .padding(.vertical, 2)
                                            }
                                        }
                                        .id(block.id)
                                        .onDrop(
                                            of: [UTType.text],
                                            delegate: BlockReorderDropDelegate(
                                                targetBlock: block,
                                                noteID: note.id,
                                                store: store,
                                                draggingBlockID: $draggingBlockID
                                            )
                                        )
                                    }
                                }
                                .padding(.bottom, 140)
                            }

                            Color.clear
                                .frame(height: 1)
                                .id("page-bottom-anchor")
                        }
                        .frame(maxWidth: maxContentWidth, alignment: .leading)
                        .padding(.horizontal, isExpandedDuo ? 32 : 12)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onScrollPhaseChange { _, newPhase in
                        if newPhase == .interacting && draggingBlockID != nil {
                            draggingBlockID = nil
                        }
                    }
                    .onChange(of: note.blocks.count) { oldCount, newCount in
                        if newCount > oldCount {
                            withAnimation(.easeOut(duration: 0.3)) {
                                scrollProxy.scrollTo("page-bottom-anchor", anchor: .bottom)
                            }
                        }
                    }
                }

                // Floating top status toast
                if showCopiedToast || errorToast != nil {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: showCopiedToast ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .foregroundStyle(showCopiedToast ? CadenceTheme.accent : .orange)
                            Text(showCopiedToast ? (note.hasAnnotations ? "Copied Markdown to clipboard" : "Copied note to clipboard") : (errorToast ?? ""))
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(CadenceTheme.inkPrimary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(CadenceTheme.elevatedSurface, in: Capsule())
                        .glassEffect(.regular, in: Capsule())
                        .shadow(color: .black.opacity(0.10), radius: 12, y: 4)
                        .padding(.top, 16)

                        Spacer()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                // Bottom-right Hold-to-Dictate button + live dictation preview
                VStack(alignment: .trailing, spacing: 14) {
                    Spacer()

                    if isHoldingPageMic && (speechService.isRecording || speechService.isFinalizing) {
                        LiveDictationBanner(
                            transcript: speechService.liveTranscript,
                            isFinalizing: speechService.isFinalizing,
                            isOnDevice: speechService.isUsingOnDeviceRecognition,
                            hint: "Speak one or a few sentences…"
                        )
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    HStack(alignment: .center) {
                        Spacer()

                        HoldToDictateButton(
                            style: .floatingCircle,
                            isRecording: speechService.isRecording && isHoldingPageMic,
                            isBusy: speechService.isFinalizing && isHoldingPageMic,
                            audioLevel: speechService.audioLevel,
                            isDisabled: false,
                            onHoldStart: beginPageDictation,
                            onHoldRelease: endPageDictation,
                            onSlideCancel: cancelPageDictation
                        )
                    }
                }
                .padding(.trailing, isExpandedDuo ? 28 : 22)
                .padding(.leading, 22)
                .padding(.bottom, isExpandedDuo ? 28 : 20)
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: speechService.isRecording)
            .animation(.easeInOut(duration: 0.2), value: showCopiedToast)
            .animation(.easeInOut(duration: 0.2), value: errorToast)
            .onDrop(
                of: [UTType.text],
                delegate: DragSessionCleanupDropDelegate(draggingBlockID: $draggingBlockID)
            )
            .onChange(of: focusedBlockID) { _, newValue in
                if newValue != nil {
                    draggingBlockID = nil
                }
            }
            .onChange(of: note.id) { _, _ in
                isEditingTitle = false
                draggingBlockID = nil
            }
        }
    }

    @ViewBuilder
    private var noteHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isEditingTitle {
                TextField("Note title", text: $titleDraft)
                    .font(.system(size: isExpandedDuo ? 28 : 24, weight: .semibold, design: .serif))
                    .foregroundStyle(CadenceTheme.inkPrimary)
                    .focused($titleFocused)
                    .submitLabel(.done)
                    .onSubmit {
                        store.updateNoteTitle(noteID: note.id, title: titleDraft)
                        isEditingTitle = false
                    }
            } else {
                Text(note.customTitle ?? note.updatedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(note.customTitle != nil
                          ? .system(size: isExpandedDuo ? 28 : 24, weight: .semibold, design: .serif)
                          : .caption.weight(.medium))
                    .foregroundStyle(note.customTitle != nil ? CadenceTheme.inkPrimary : CadenceTheme.inkTertiary)
                    .onTapGesture {
                        titleDraft = note.customTitle ?? ""
                        isEditingTitle = true
                        titleFocused = true
                    }
            }

            HStack(spacing: 8) {
                Text("\(note.blocks.count) \(note.blocks.count == 1 ? "block" : "blocks")")
                Text("·")
                Text("\(note.wordCount) \(note.wordCount == 1 ? "word" : "words")")
                Text("·")
                Text("Tap to edit, hold & drag to reorder")
            }
            .font(.caption2)
            .foregroundStyle(CadenceTheme.inkTertiary)
        }
    }

    private func emptyPageCanvas(availableHeight: CGFloat) -> some View {
        VStack(spacing: 12) {
            Spacer(minLength: availableHeight * 0.34)

            Text("Blank Page")
                .font(.system(size: isExpandedDuo ? 28 : 24, weight: .regular, design: .serif))
                .foregroundStyle(CadenceTheme.inkTertiary.opacity(0.65))

            Text("Hold the microphone in the bottom right\nand speak your first sentence.")
                .font(.subheadline)
                .foregroundStyle(CadenceTheme.inkTertiary.opacity(0.85))
                .multilineTextAlignment(.center)
                .lineSpacing(3)

            Spacer(minLength: availableHeight * 0.35)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
    }

    private func beginPageDictation() {
        errorToast = nil
        isHoldingPageMic = true
        let pressID = UUID()
        activePressID = pressID

        Task {
            let started = await speechService.startDictation()
            if !started {
                isHoldingPageMic = false
                if let error = speechService.statusError {
                    showErrorToast(error)
                }
                return
            }
            if activePressID != pressID || !isHoldingPageMic {
                speechService.cancelDictation()
            }
        }
    }

    private func endPageDictation() {
        guard isHoldingPageMic else { return }
        activePressID = UUID()

        let currentNoteID = note.id

        Task {
            let rawTranscript = await speechService.stopDictation()
            isHoldingPageMic = false

            // Discard empty or pure filler-only accidental taps (e.g. "um") before inserting a block
            let meaningfulPreview = LocalLLMService.heuristicPolish(rawTranscript)
            guard !meaningfulPreview.isEmpty else { return }

            guard let insertedBlock = store.appendBlock(
                to: currentNoteID,
                text: meaningfulPreview,
                rawTranscript: rawTranscript
            ) else { return }

            store.setProcessing(true, for: insertedBlock.id)
            let polished = await llmService.polishDictation(rawTranscript: rawTranscript)
            if !polished.isEmpty {
                store.setInitialPolishedText(
                    noteID: currentNoteID,
                    blockID: insertedBlock.id,
                    polishedText: polished
                )
            }
            store.setProcessing(false, for: insertedBlock.id)
            Haptics.notification(.success)
        }
    }

    private func cancelPageDictation() {
        isHoldingPageMic = false
        activePressID = UUID()
        speechService.cancelDictation()
    }

    private func showErrorToast(_ message: String) {
        errorToast = message
        Task {
            try? await Task.sleep(for: .seconds(3.0))
            if errorToast == message {
                errorToast = nil
            }
        }
    }
}
