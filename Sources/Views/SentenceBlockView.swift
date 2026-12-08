import SwiftUI

struct DashedBlockDivider: View {
    var body: some View {
        GeometryReader { geometry in
            Path { path in
                let y = geometry.size.height / 2
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: geometry.size.width, y: y))
            }
            .stroke(
                CadenceTheme.inkTertiary.opacity(0.28),
                style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [4, 5])
            )
        }
        .frame(height: 1)
        .padding(.horizontal, 14)
        .accessibilityHidden(true)
    }
}

struct SentenceBlockView: View {
    let block: SentenceBlock
    let isExpandedDuo: Bool
    let isProcessing: Bool
    let isBeingDragged: Bool
    let isFocused: Bool
    let blockFocusNamespace: Namespace.ID
    let onTap: () -> Void

    @State private var isShimmering = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Invisible height anchor so surrounding blocks never jump while this block is focused
            blockContent
                .hidden()

            if !isFocused {
                blockContent
                    .background(blockBackground)
                    .overlay(blockBorderOverlay)
                    .matchedGeometryEffect(id: block.id, in: blockFocusNamespace)
                    .contentShape(Rectangle())
                    .opacity(isBeingDragged ? 0.25 : 1.0)
                    .scaleEffect(isBeingDragged ? 0.985 : 1.0)
                    .animation(.snappy(duration: 0.2), value: isBeingDragged)
                    .animation(.easeInOut(duration: 0.22), value: block.kind)
                    .onTapGesture {
                        Haptics.selection()
                        onTap()
                    }
            }
        }
        .padding(.vertical, block.isAnnotation ? 4 : 0)
        .onAppear {
            if isProcessing {
                startShimmer()
            }
        }
        .onChange(of: isProcessing) { _, processing in
            if processing {
                startShimmer()
            } else {
                isShimmering = false
            }
        }
    }

    @ViewBuilder
    private var blockBackground: some View {
        if block.isAnnotation {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(CadenceTheme.annotationBackground)
        } else {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isProcessing ? CadenceTheme.blockHoverSurface : CadenceTheme.pageBackground.opacity(0.001))
        }
    }

    @ViewBuilder
    private var blockBorderOverlay: some View {
        if block.isAnnotation {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(CadenceTheme.annotationBorder, lineWidth: 1)
        }
    }

    private var blockContent: some View {
        HStack(alignment: .top, spacing: 12) {
            if block.isAnnotation {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(CadenceTheme.annotationAccent)
                    .frame(width: 3)
                    .padding(.vertical, 2)
            }

            VStack(alignment: .leading, spacing: 6) {
                if block.isAnnotation {
                    HStack(spacing: 5) {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text("ANNOTATION")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .tracking(0.8)
                    }
                    .foregroundStyle(CadenceTheme.annotationAccent)
                }

                Text(block.text)
                    .font(block.isAnnotation
                          ? CadenceTheme.pageAnnotationFont(isExpandedDuo: isExpandedDuo)
                          : CadenceTheme.pageBodyFont(isExpandedDuo: isExpandedDuo))
                    .lineSpacing(block.isAnnotation ? 4 : (isExpandedDuo ? 7 : 6))
                    .foregroundStyle(block.isAnnotation ? CadenceTheme.inkPrimary.opacity(0.88) : CadenceTheme.inkPrimary)
                    .opacity(isProcessing ? (isShimmering ? 0.55 : 0.85) : 1.0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .animation(.easeInOut(duration: 0.25), value: block.text)

                if isProcessing {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.caption2)
                            .symbolEffect(.pulse)
                        Text("Polishing…")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(CadenceTheme.accent)
                    .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, block.isAnnotation ? 12 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func startShimmer() {
        withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
            isShimmering = true
        }
    }
}

struct DraggedBlockPreview: View {
    let block: SentenceBlock
    let isExpandedDuo: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if block.isAnnotation {
                HStack(spacing: 4) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text("ANNOTATION")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .tracking(0.8)
                }
                .foregroundStyle(CadenceTheme.annotationAccent)
            }

            Text(block.text)
                .font(block.isAnnotation
                      ? CadenceTheme.pageAnnotationFont(isExpandedDuo: isExpandedDuo)
                      : CadenceTheme.pageBodyFont(isExpandedDuo: isExpandedDuo))
                .lineSpacing(block.isAnnotation ? 4 : (isExpandedDuo ? 7 : 6))
                .foregroundStyle(CadenceTheme.inkPrimary)
                .lineLimit(4)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: isExpandedDuo ? 560 : 340, alignment: .leading)
        .background(
            block.isAnnotation ? CadenceTheme.annotationBackground : CadenceTheme.elevatedSurface,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(block.isAnnotation ? CadenceTheme.annotationBorder : CadenceTheme.hairline, lineWidth: 1)
        )
    }
}
