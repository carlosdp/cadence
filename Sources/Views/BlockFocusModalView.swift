import SwiftUI

struct BlockFocusModalView: View {
    let noteID: UUID
    let block: SentenceBlock
    let isExpandedDuo: Bool
    let isProcessing: Bool
    let blockFocusNamespace: Namespace.ID
    let store: NotesStore
    let speechService: SpeechDictationService
    let llmService: LocalLLMService
    let onDismiss: () -> Void
    let onBlockDeleted: (SentenceBlock, Int) -> Void

    @State private var isEditingManually = false
    @State private var manualDraft = ""
    @State private var isHoldingToEdit = false
    @State private var activePressID = UUID()
    @State private var statusBanner: String?
    @State private var showRawTranscript = false
    @FocusState private var manualEditorFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let maxCardWidth: CGFloat = isExpandedDuo ? 580 : min(geometry.size.width - 32, 460)

            VStack(spacing: 18) {
                Spacer(minLength: 24)

                // Enlarged focused block card — expands smoothly via shared geometry from the tapped block
                VStack(alignment: .leading, spacing: 16) {
                    modalHeader

                    Divider()
                        .overlay(CadenceTheme.hairline)

                    blockTextArea

                    if let statusBanner {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.caption2)
                            Text(statusBanner)
                                .font(.caption)
                                .lineLimit(2)
                        }
                        .foregroundStyle(CadenceTheme.inkSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(CadenceTheme.blockHoverSurface, in: Capsule())
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    } else if let lastCommand = block.lastCommand, block.versionCount > 1 {
                        HStack(spacing: 6) {
                            Image(systemName: "quote.opening")
                                .font(.caption2)
                            Text("Last edit: \(lastCommand)")
                                .font(.caption)
                                .lineLimit(1)
                        }
                        .foregroundStyle(CadenceTheme.inkTertiary)
                    }

                    if let raw = block.rawTranscript,
                       !raw.isEmpty,
                       raw.caseInsensitiveCompare(block.text) != .orderedSame {
                        DisclosureGroup(isExpanded: $showRawTranscript) {
                            Text(raw)
                                .font(.footnote)
                                .foregroundStyle(CadenceTheme.inkSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                        } label: {
                            Text("Original dictation")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(CadenceTheme.inkTertiary)
                        }
                        .tint(CadenceTheme.inkTertiary)
                    }
                }
                .padding(isExpandedDuo ? 28 : 22)
                .frame(maxWidth: maxCardWidth)
                .background(
                    block.isAnnotation ? CadenceTheme.annotationBackground : CadenceTheme.elevatedSurface,
                    in: RoundedRectangle(cornerRadius: 26, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .strokeBorder(block.isAnnotation ? CadenceTheme.annotationBorder : CadenceTheme.hairline, lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.28), radius: 34, y: 16)
                .animation(.easeInOut(duration: 0.2), value: block.kind)
                .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .onTapGesture {}
                .matchedGeometryEffect(id: block.id, in: blockFocusNamespace)

                // Live spoken command preview while holding
                if speechService.isRecording || speechService.isFinalizing {
                    LiveDictationBanner(
                        transcript: speechService.liveTranscript,
                        isFinalizing: speechService.isFinalizing,
                        isOnDevice: speechService.isUsingOnDeviceRecognition,
                        hint: "Say how you'd like to edit this block…"
                    )
                    .frame(maxWidth: maxCardWidth)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Hold-to-edit voice button
                VStack(spacing: 10) {
                    HoldToDictateButton(
                        style: .modalPill(label: "Hold to Edit with Voice"),
                        isRecording: speechService.isRecording && isHoldingToEdit,
                        isBusy: isProcessing || (speechService.isFinalizing && isHoldingToEdit),
                        audioLevel: speechService.audioLevel,
                        isDisabled: isEditingManually,
                        onHoldStart: beginVoiceEditHold,
                        onHoldRelease: endVoiceEditHold,
                        onSlideCancel: cancelVoiceEditHold
                    )

                    if !speechService.isRecording && !isProcessing {
                        Text("Tap outside to dismiss • Try “make it shorter” or “sound warmer”")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))

                Spacer(minLength: 24)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(response: 0.3, dampingFraction: 0.84), value: speechService.isRecording)
            .animation(.easeInOut(duration: 0.2), value: statusBanner)
            .onAppear {
                llmService.beginEditSession(for: block.id)
            }
            .onDisappear {
                commitManualEditIfNeeded()
                llmService.endEditSession()
            }
        }
    }

    private var modalHeader: some View {
        HStack(spacing: 8) {
            // Toggle between Regular Text and Annotation / Marker block
            Button {
                if let nextKind = store.toggleBlockKind(noteID: noteID, blockID: block.id) {
                    Haptics.selection()
                    statusBanner = nextKind == .annotation
                        ? "Marked as annotation (exported as Markdown callout)"
                        : "Switched back to regular text"
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: block.isAnnotation ? "pin.fill" : "pin")
                        .font(.system(size: 12, weight: .semibold))
                    Text(block.isAnnotation ? "Annotation" : "Mark Note")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(block.isAnnotation ? .white : CadenceTheme.inkSecondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    block.isAnnotation ? CadenceTheme.annotationAccent : CadenceTheme.blockHoverSurface,
                    in: Capsule()
                )
            }
            .disabled(isProcessing || speechService.isRecording)
            .accessibilityLabel(block.isAnnotation ? "Convert annotation to regular text" : "Convert block to annotation")

            if block.versionCount > 1 {
                Text("v\(block.currentVersionNumber)/\(block.versionCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(CadenceTheme.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(CadenceTheme.accent.opacity(0.12), in: Capsule())
            }

            Spacer()

            // Per-block Undo
            Button {
                if store.undoBlock(noteID: noteID, blockID: block.id) {
                    llmService.noteUserRevertedEdit(blockID: block.id, direction: "undid")
                    Haptics.selection()
                    statusBanner = nil
                }
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(CadenceTheme.blockHoverSurface, in: Circle())
            }
            .foregroundStyle(block.canUndo ? CadenceTheme.inkPrimary : CadenceTheme.inkTertiary.opacity(0.45))
            .disabled(!block.canUndo || isProcessing || speechService.isRecording)
            .accessibilityLabel("Undo block edit")

            // Per-block Redo
            Button {
                if store.redoBlock(noteID: noteID, blockID: block.id) {
                    llmService.noteUserRevertedEdit(blockID: block.id, direction: "redid")
                    Haptics.selection()
                    statusBanner = nil
                }
            } label: {
                Image(systemName: "arrow.uturn.forward")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(CadenceTheme.blockHoverSurface, in: Circle())
            }
            .foregroundStyle(block.canRedo ? CadenceTheme.inkPrimary : CadenceTheme.inkTertiary.opacity(0.45))
            .disabled(!block.canRedo || isProcessing || speechService.isRecording)
            .accessibilityLabel("Redo block edit")

            // Optional manual keyboard edit toggle
            Button {
                if isEditingManually {
                    commitManualEditIfNeeded()
                } else {
                    manualDraft = block.text
                    isEditingManually = true
                    manualEditorFocused = true
                }
                Haptics.selection()
            } label: {
                Image(systemName: isEditingManually ? "checkmark" : "keyboard")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(
                        isEditingManually ? CadenceTheme.accent.opacity(0.16) : CadenceTheme.blockHoverSurface,
                        in: Circle()
                    )
            }
            .foregroundStyle(isEditingManually ? CadenceTheme.accent : CadenceTheme.inkSecondary)
            .disabled(isProcessing || speechService.isRecording)
            .accessibilityLabel(isEditingManually ? "Save text edit" : "Edit text manually")

            // Delete block
            Button {
                Haptics.notification(.warning)
                if let removed = store.deleteBlock(noteID: noteID, blockID: block.id) {
                    onDismiss()
                    onBlockDeleted(removed.block, removed.index)
                }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(Color.red.opacity(0.10), in: Circle())
            }
            .foregroundStyle(Color.red.opacity(0.85))
            .disabled(isProcessing || speechService.isRecording)
            .accessibilityLabel("Delete block")
        }
    }

    @ViewBuilder
    private var blockTextArea: some View {
        if isEditingManually {
            TextEditor(text: $manualDraft)
                .font(block.isAnnotation
                      ? CadenceTheme.modalAnnotationFont(isExpandedDuo: isExpandedDuo)
                      : CadenceTheme.modalBodyFont(isExpandedDuo: isExpandedDuo))
                .foregroundStyle(CadenceTheme.inkPrimary)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 110, maxHeight: 240)
                .focused($manualEditorFocused)
        } else {
            ZStack {
                ViewThatFits(in: .vertical) {
                    modalBodyText
                        .fixedSize(horizontal: false, vertical: true)

                    ScrollView {
                        modalBodyText
                    }
                    .frame(maxHeight: 280)
                }

                if isProcessing {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Rewriting with On-Device AI…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(CadenceTheme.accent)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(CadenceTheme.elevatedSurface.opacity(0.95), in: Capsule())
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                }
            }
            .frame(minHeight: 72)
        }
    }

    private var modalBodyText: some View {
        Text(block.text)
            .font(block.isAnnotation
                  ? CadenceTheme.modalAnnotationFont(isExpandedDuo: isExpandedDuo)
                  : CadenceTheme.modalBodyFont(isExpandedDuo: isExpandedDuo))
            .lineSpacing(block.isAnnotation ? 5 : (isExpandedDuo ? 9 : 7))
            .foregroundStyle(CadenceTheme.inkPrimary)
            .opacity(isProcessing ? 0.35 : 1.0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.easeInOut(duration: 0.25), value: block.text)
    }

    private func commitManualEditIfNeeded() {
        guard isEditingManually else { return }
        manualEditorFocused = false
        isEditingManually = false
        if store.applyBlockEdit(noteID: noteID, blockID: block.id, newText: manualDraft, command: "Manual edit") {
            statusBanner = "Updated text"
        }
    }

    private func beginVoiceEditHold() {
        statusBanner = nil
        isHoldingToEdit = true
        let pressID = UUID()
        activePressID = pressID

        Task {
            let started = await speechService.startDictation()
            if !started {
                if let error = speechService.statusError {
                    statusBanner = error
                }
                isHoldingToEdit = false
                return
            }
            if activePressID != pressID || !isHoldingToEdit {
                speechService.cancelDictation()
            }
        }
    }

    private func endVoiceEditHold() {
        guard isHoldingToEdit else { return }
        isHoldingToEdit = false
        activePressID = UUID()

        Task {
            let command = await speechService.stopDictation()
            guard !command.isEmpty else {
                statusBanner = "Didn't catch a command. Hold and try again."
                return
            }

            let targetBlockID = block.id
            let latestBlock = store.block(in: noteID, blockID: targetBlockID) ?? block
            let currentText = latestBlock.text

            store.setProcessing(true, for: targetBlockID)
            let outcome = await llmService.editBlock(
                blockID: targetBlockID,
                currentText: currentText,
                spokenCommand: command,
                priorEdits: latestBlock.editHistory
            )
            store.setProcessing(false, for: targetBlockID)

            switch outcome {
            case .updated(let revised):
                if store.applyBlockEdit(noteID: noteID, blockID: targetBlockID, newText: revised, command: command) {
                    Haptics.notification(.success)
                    statusBanner = "Applied: “\(command)”"
                } else {
                    statusBanner = "No change needed."
                }
            case .deleteRequested:
                Haptics.notification(.warning)
                if let removed = store.deleteBlock(noteID: noteID, blockID: targetBlockID) {
                    onDismiss()
                    onBlockDeleted(removed.block, removed.index)
                }
            case .unchanged(let reason):
                statusBanner = reason ?? "No change applied."
            }
        }
    }

    private func cancelVoiceEditHold() {
        isHoldingToEdit = false
        activePressID = UUID()
        speechService.cancelDictation()
    }
}
