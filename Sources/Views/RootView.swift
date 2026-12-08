import SwiftUI

private extension ToolbarContent {
    @ToolbarContentBuilder
    func duoVerticalPreferred() -> some ToolbarContent {
        if #available(iOS 27.1, *) {
            self.axisBehavior(.verticalPreferred)
        } else {
            self
        }
    }
}

private extension View {
    @ViewBuilder
    func duoVerticalBarAutomatic() -> some View {
        if #available(iOS 27.1, *) {
            self
                .toolbarVerticalBehavior(.automatic)
                .toolbarVerticalCompressionBehavior(.prefersToolbarItems)
        } else {
            self
        }
    }
}

struct DeletedBlockUndoState: Equatable {
    let noteID: UUID
    let block: SentenceBlock
    let index: Int
}

struct RootView: View {
    @State private var store = NotesStore()
    @State private var speechService = SpeechDictationService()
    @State private var llmService = LocalLLMService()

    @State private var showSidebar = false
    @GestureState private var sidebarCloseDragX: CGFloat = 0
    @GestureState private var edgeOpenDragX: CGFloat = 0
    @State private var focusedBlockID: UUID?
    @State private var deletedUndoState: DeletedBlockUndoState?
    @State private var undoDismissTask: Task<Void, Never>?
    @State private var showCopiedToast = false

    @Namespace private var blockFocusNamespace
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        GeometryReader { geometry in
            let isExpandedDuo = geometry.size.width >= 620 || horizontalSizeClass == .regular
            let expandedSidebarWidth = min(300, geometry.size.width * 0.34)
            let portraitSidebarWidth = min(312, geometry.size.width * 0.80)
            let activeSidebarWidth = isExpandedDuo ? expandedSidebarWidth : portraitSidebarWidth

            let rawVisibleWidth: CGFloat = showSidebar
                ? (activeSidebarWidth + sidebarCloseDragX)
                : edgeOpenDragX
            let visibleSidebarWidth = min(activeSidebarWidth, max(0, rawVisibleWidth))
            let isSidebarVisible = visibleSidebarWidth > 0.5
            let isPortraitSidebarBlocking = !isExpandedDuo && (showSidebar || isSidebarVisible)
            let canCopyNote = !(store.selectedNote?.blocks.isEmpty ?? true)

            ZStack {
                NavigationStack {
                    HStack(spacing: 0) {
                        // Expanded / unfolded iPhone Duo: continuous zero-jitter edge-to-edge sidebar
                        if isExpandedDuo {
                            sidebarView(
                                width: expandedSidebarWidth,
                                topInset: max(24, geometry.safeAreaInsets.top + 12),
                                bottomInset: geometry.safeAreaInsets.bottom,
                                isOverlayDrawer: false
                            )
                            .frame(width: expandedSidebarWidth)
                            .frame(width: visibleSidebarWidth, alignment: .trailing)
                            .ignoresSafeArea(edges: .vertical)
                            .clipped()
                            .allowsHitTesting(showSidebar)
                            .animation(.interactiveSpring(response: 0.26, dampingFraction: 0.88), value: sidebarCloseDragX == 0)
                            .animation(.interactiveSpring(response: 0.26, dampingFraction: 0.88), value: edgeOpenDragX == 0)

                            if visibleSidebarWidth > 0.5 {
                                Divider()
                                    .overlay(CadenceTheme.hairline)
                                    .ignoresSafeArea(edges: .vertical)
                            }
                        }

                        if let activeNote = store.selectedNote {
                            NotePageView(
                                note: activeNote,
                                isExpandedDuo: isExpandedDuo,
                                focusedBlockID: focusedBlockID,
                                blockFocusNamespace: blockFocusNamespace,
                                showCopiedToast: showCopiedToast,
                                store: store,
                                speechService: speechService,
                                llmService: llmService,
                                onSelectBlock: { blockID in
                                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                                        focusedBlockID = blockID
                                    }
                                },
                                onBlockDeleted: { block, index in
                                    presentUndoDelete(noteID: activeNote.id, block: block, index: index)
                                }
                            )
                        }
                    }
                    .background(CadenceTheme.pageBackground.ignoresSafeArea())
                    .toolbarTitleDisplayMode(.inline)
                    .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                    .duoVerticalBarAutomatic()
                    .toolbar {
                        // Static native ToolbarItems using systemImage labels so UIKit renders
                        // real UIImages in iPhone Duo's right Vertical Bar without ever dropping icons.
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Saved Notes", systemImage: "sidebar.left") {
                                Haptics.selection()
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                                    showSidebar.toggle()
                                }
                            }
                            .tint(CadenceTheme.inkPrimary)
                            .accessibilityLabel("Saved notes")
                        }
                        .duoVerticalPreferred()

                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Copy Note", systemImage: "doc.on.doc") {
                                guard let activeNote = store.selectedNote, !activeNote.blocks.isEmpty else { return }
                                UIPasteboard.general.string = activeNote.markdownExport
                                Haptics.notification(.success)
                                triggerCopiedToast()
                            }
                            .tint(CadenceTheme.inkPrimary)
                            .disabled(!canCopyNote)
                            .accessibilityLabel("Copy note as Markdown")
                        }
                        .duoVerticalPreferred()

                        ToolbarItem(placement: .topBarTrailing) {
                            Button("New Note", systemImage: "square.and.pencil") {
                                Haptics.impact(.light)
                                _ = store.createNewNote()
                                if !isExpandedDuo && showSidebar {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
                                        showSidebar = false
                                    }
                                }
                            }
                            .tint(CadenceTheme.inkPrimary)
                            .accessibilityLabel("New note")
                        }
                        .duoVerticalPreferred()
                    }
                }
                .allowsHitTesting(!isPortraitSidebarBlocking && focusedBlockID == nil)

                // Left-edge swipe-right zone to interactively open the sidebar in BOTH portrait & unfolded Duo
                if !showSidebar && focusedBlockID == nil {
                    HStack(spacing: 0) {
                        Color.clear
                            .frame(width: 30)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 12, coordinateSpace: .global)
                                    .updating($edgeOpenDragX) { value, state, _ in
                                        let isHorizontal = abs(value.translation.width) > abs(value.translation.height)
                                        guard isHorizontal, value.translation.width > 0 else { return }
                                        state = min(activeSidebarWidth, value.translation.width)
                                    }
                                    .onEnded { value in
                                        let isHorizontal = abs(value.translation.width) > abs(value.translation.height)
                                        guard isHorizontal else { return }
                                        let shouldOpen = value.translation.width > 56 || value.predictedEndTranslation.width > 130
                                        if shouldOpen {
                                            Haptics.selection()
                                            withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                                                showSidebar = true
                                            }
                                        }
                                    }
                            )
                        Spacer()
                    }
                    .ignoresSafeArea(edges: .vertical)
                    .zIndex(5)
                }

                // Portrait / folded: continuous 120fps slide-in left sidebar drawer over dimmed scrim
                if !isExpandedDuo {
                    let progress = max(0, min(1, visibleSidebarWidth / portraitSidebarWidth))

                    ZStack(alignment: .leading) {
                        Color.black.opacity(0.36 * progress)
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                Haptics.selection()
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
                                    showSidebar = false
                                }
                            }
                            .allowsHitTesting(isPortraitSidebarBlocking)

                        sidebarView(
                            width: portraitSidebarWidth,
                            topInset: max(18, geometry.safeAreaInsets.top + 10),
                            bottomInset: geometry.safeAreaInsets.bottom,
                            isOverlayDrawer: true
                        )
                        .frame(width: portraitSidebarWidth)
                        .ignoresSafeArea(edges: .vertical)
                        .offset(x: visibleSidebarWidth - portraitSidebarWidth)
                        .shadow(color: .black.opacity(0.18 * progress), radius: 22, x: 4)
                        .allowsHitTesting(showSidebar)
                        .animation(.interactiveSpring(response: 0.26, dampingFraction: 0.88), value: sidebarCloseDragX == 0)
                        .animation(.interactiveSpring(response: 0.26, dampingFraction: 0.88), value: edgeOpenDragX == 0)
                    }
                    .allowsHitTesting(isPortraitSidebarBlocking)
                    .accessibilityHidden(!showSidebar)
                    .zIndex(7)
                }

                // Undo deleted block toast
                if let undoState = deletedUndoState, focusedBlockID == nil {
                    VStack {
                        Spacer()
                        HStack(spacing: 14) {
                            Text("Block deleted")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(CadenceTheme.inkPrimary)

                            Button("Undo") {
                                undoDismissTask?.cancel()
                                withAnimation(.snappy) {
                                    store.restoreBlock(undoState.block, at: undoState.index, in: undoState.noteID)
                                    deletedUndoState = nil
                                }
                                Haptics.selection()
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(CadenceTheme.accent)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(CadenceTheme.elevatedSurface, in: Capsule())
                        .glassEffect(.regular, in: Capsule())
                        .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
                        .padding(.bottom, 102)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(8)
                }

                // Full-screen pure-opacity dimmed backdrop (never scales or pops)
                if focusedBlockID != nil {
                    Color.black.opacity(0.52)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard !speechService.isRecording,
                                  !(focusedBlockID.map { store.isProcessing(blockID: $0) } ?? false) else { return }
                            Haptics.selection()
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                                focusedBlockID = nil
                            }
                        }
                        .transition(.opacity)
                        .zIndex(9)
                }

                // Shared-geometry expanded Block Focus Modal
                if let activeNote = store.selectedNote,
                   let focusedID = focusedBlockID,
                   let focusedBlock = store.block(in: activeNote.id, blockID: focusedID) {
                    BlockFocusModalView(
                        noteID: activeNote.id,
                        block: focusedBlock,
                        isExpandedDuo: isExpandedDuo,
                        isProcessing: store.isProcessing(blockID: focusedBlock.id),
                        blockFocusNamespace: blockFocusNamespace,
                        store: store,
                        speechService: speechService,
                        llmService: llmService,
                        onDismiss: {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                                focusedBlockID = nil
                            }
                        },
                        onBlockDeleted: { block, index in
                            presentUndoDelete(noteID: activeNote.id, block: block, index: index)
                        }
                    )
                    .transition(.identity)
                    .zIndex(10)
                }
            }
            .task {
                llmService.prewarm()
                speechService.prepareEngine()
            }
        }
    }

    private func sidebarView(
        width: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        isOverlayDrawer: Bool
    ) -> some View {
        NotesListView(
            store: store,
            topInset: topInset,
            bottomInset: bottomInset,
            isOverlayDrawer: isOverlayDrawer,
            onSelectNote: { noteID in
                store.selectNote(noteID)
                if isOverlayDrawer {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
                        showSidebar = false
                    }
                }
            },
            onCreateNewNote: {
                _ = store.createNewNote()
                if isOverlayDrawer {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
                        showSidebar = false
                    }
                }
            },
            onClose: isOverlayDrawer ? {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
                    showSidebar = false
                }
            } : nil
        )
        .simultaneousGesture(
            DragGesture(minimumDistance: 16, coordinateSpace: .global)
                .updating($sidebarCloseDragX) { value, state, _ in
                    guard showSidebar else { return }
                    let isHorizontal = abs(value.translation.width) > abs(value.translation.height) * 1.2
                    guard isHorizontal, value.translation.width < 0 else { return }
                    state = max(-width, value.translation.width)
                }
                .onEnded { value in
                    guard showSidebar else { return }
                    let isHorizontal = abs(value.translation.width) > abs(value.translation.height) * 1.2
                    guard isHorizontal else { return }
                    let shouldDismiss = value.translation.width < -64 || value.predictedEndTranslation.width < -140
                    if shouldDismiss {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
                            showSidebar = false
                        }
                    }
                }
        )
    }

    private func triggerCopiedToast() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showCopiedToast = true
        }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            withAnimation(.easeInOut(duration: 0.2)) {
                showCopiedToast = false
            }
        }
    }

    private func presentUndoDelete(noteID: UUID, block: SentenceBlock, index: Int) {
        undoDismissTask?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            deletedUndoState = DeletedBlockUndoState(noteID: noteID, block: block, index: index)
        }
        undoDismissTask = Task {
            try? await Task.sleep(for: .seconds(4.5))
            if !Task.isCancelled {
                withAnimation(.easeOut(duration: 0.2)) {
                    deletedUndoState = nil
                }
            }
        }
    }
}
