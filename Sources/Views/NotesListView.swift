import SwiftUI

struct NotesListView: View {
    let store: NotesStore
    let topInset: CGFloat
    let bottomInset: CGFloat
    let isOverlayDrawer: Bool
    let onSelectNote: (UUID) -> Void
    let onCreateNewNote: () -> Void
    let onClose: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, isOverlayDrawer ? 20 : 24)
                .padding(.top, topInset)
                .padding(.bottom, 14)

            Divider()
                .overlay(CadenceTheme.hairline)

            List {
                ForEach(store.notes) { note in
                    let isSelected = note.id == store.selectedNote?.id
                    Button {
                        Haptics.selection()
                        onSelectNote(note.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(note.displayTitle)
                                    .font(.system(size: 16, weight: isSelected ? .semibold : .medium, design: .serif))
                                    .foregroundStyle(CadenceTheme.inkPrimary)
                                    .lineLimit(1)

                                Spacer(minLength: 8)

                                Text(note.updatedAt, style: .relative)
                                    .font(.caption2)
                                    .foregroundStyle(CadenceTheme.inkTertiary)
                            }

                            Text(note.previewText)
                                .font(.footnote)
                                .foregroundStyle(CadenceTheme.inkSecondary)
                                .lineLimit(2)

                            if !note.blocks.isEmpty {
                                Text("\(note.blocks.count) \(note.blocks.count == 1 ? "block" : "blocks") · \(note.wordCount) words")
                                    .font(.caption2)
                                    .foregroundStyle(CadenceTheme.inkTertiary)
                            }
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(isSelected ? CadenceTheme.accent.opacity(0.11) : .clear)
                        )
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(CadenceTheme.hairline)
                    .listRowInsets(EdgeInsets(
                        top: 4,
                        leading: isOverlayDrawer ? 12 : 16,
                        bottom: 4,
                        trailing: isOverlayDrawer ? 12 : 16
                    ))
                    .contextMenu {
                        Button(role: .destructive) {
                            Haptics.notification(.warning)
                            store.deleteNote(id: note.id)
                        } label: {
                            Label("Delete Note", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .safeAreaPadding(.bottom, bottomInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CadenceTheme.sidebarBackground)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Notes")
                    .font(.system(size: 22, weight: .semibold, design: .serif))
                    .foregroundStyle(CadenceTheme.inkPrimary)
                Text("\(store.notes.count) saved")
                    .font(.caption)
                    .foregroundStyle(CadenceTheme.inkTertiary)
            }

            Spacer()

            Button {
                Haptics.impact(.light)
                onCreateNewNote()
            } label: {
                Label("New", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(CadenceTheme.accent, in: Capsule())
            }

            if let onClose {
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CadenceTheme.inkSecondary)
                        .frame(width: 30, height: 30)
                        .background(CadenceTheme.blockHoverSurface, in: Circle())
                }
                .accessibilityLabel("Close notes list")
            }
        }
    }
}
