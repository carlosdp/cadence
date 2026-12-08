import SwiftUI

struct HoldToDictateButton: View {
    enum Style {
        case floatingCircle
        case modalPill(label: String)
    }

    let style: Style
    let isRecording: Bool
    let isBusy: Bool
    let audioLevel: Float
    let isDisabled: Bool
    let onHoldStart: () -> Void
    let onHoldRelease: () -> Void
    let onSlideCancel: () -> Void

    @State private var isPressing = false
    @State private var isCancelling = false
    @State private var horizontalOffset: CGFloat = 0

    private let cancelThreshold: CGFloat = 86

    var body: some View {
        ZStack {
            if isRecording && !isCancelling {
                pulseRings
            }

            buttonSurface
                .scaleEffect(isPressing ? (isCancelling ? 0.94 : 1.09) : 1.0)
                .offset(x: horizontalOffset)
                .animation(.spring(response: 0.24, dampingFraction: 0.68), value: isPressing)
                .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isCancelling)
                .animation(.interactiveSpring(response: 0.15, dampingFraction: 0.8), value: horizontalOffset)
        }
        .opacity(isDisabled ? 0.45 : 1.0)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !isDisabled && !isBusy else { return }

                    if !isPressing {
                        isPressing = true
                        isCancelling = false
                        horizontalOffset = 0
                        Haptics.impact(.medium)
                        onHoldStart()
                    }

                    let dragLeft = max(0, -value.translation.width)
                    horizontalOffset = -min(dragLeft * 0.42, 48)
                    let shouldCancel = dragLeft >= cancelThreshold
                    if shouldCancel != isCancelling {
                        isCancelling = shouldCancel
                        Haptics.selection()
                    }
                }
                .onEnded { _ in
                    guard isPressing else { return }
                    let cancelled = isCancelling
                    isPressing = false
                    isCancelling = false
                    horizontalOffset = 0

                    if cancelled {
                        Haptics.notification(.warning)
                        onSlideCancel()
                    } else {
                        Haptics.impact(.light)
                        onHoldRelease()
                    }
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint("Press and hold to speak, then release when finished. Slide left to cancel.")
    }

    private var accessibilityLabelText: String {
        switch style {
        case .floatingCircle:
            return isRecording ? "Listening" : "Hold to dictate sentence"
        case .modalPill(let label):
            return isRecording ? "Listening for edit command" : label
        }
    }

    @ViewBuilder
    private var pulseRings: some View {
        let level = CGFloat(max(0.08, audioLevel))
        switch style {
        case .floatingCircle:
            Circle()
                .fill(CadenceTheme.recordingGlow.opacity(0.20 + Double(level) * 0.16))
                .frame(width: 68 + level * 34, height: 68 + level * 34)
                .animation(.easeOut(duration: 0.09), value: audioLevel)
            Circle()
                .stroke(CadenceTheme.recordingGlow.opacity(0.35), lineWidth: 1.5)
                .frame(width: 78 + level * 46, height: 78 + level * 46)
                .animation(.easeOut(duration: 0.12), value: audioLevel)
        case .modalPill:
            Capsule()
                .fill(CadenceTheme.recordingGlow.opacity(0.18 + Double(level) * 0.16))
                .frame(width: 248 + level * 26, height: 62 + level * 14)
                .animation(.easeOut(duration: 0.09), value: audioLevel)
        }
    }

    @ViewBuilder
    private var buttonSurface: some View {
        let activeColor: Color = isCancelling
            ? .secondary
            : (isRecording ? CadenceTheme.recordingGlow : CadenceTheme.accent)

        switch style {
        case .floatingCircle:
            ZStack {
                if isBusy {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: isCancelling ? "xmark" : (isRecording ? "waveform" : "mic.fill"))
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                        .symbolEffect(.variableColor.iterative, isActive: isRecording && !isCancelling)
                }
            }
            .frame(width: 64, height: 64)
            .background(activeColor, in: Circle())
            .glassEffect(.regular.tint(activeColor).interactive(), in: Circle())
            .shadow(color: activeColor.opacity(isRecording ? 0.42 : 0.25), radius: isRecording ? 18 : 12, y: 6)

        case .modalPill(let label):
            HStack(spacing: 10) {
                if isBusy {
                    ProgressView()
                        .tint(.white)
                        .controlSize(.small)
                } else {
                    Image(systemName: isCancelling ? "xmark" : (isRecording ? "waveform" : "mic.fill"))
                        .font(.system(size: 18, weight: .semibold))
                        .symbolEffect(.variableColor.iterative, isActive: isRecording && !isCancelling)
                }

                Text(pillTitle(defaultLabel: label))
                    .font(.system(size: 16, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 24)
            .frame(height: 54)
            .background(activeColor, in: Capsule())
            .glassEffect(.regular.tint(activeColor).interactive(), in: Capsule())
            .shadow(color: activeColor.opacity(isRecording ? 0.38 : 0.22), radius: 14, y: 6)
        }
    }

    private func pillTitle(defaultLabel: String) -> String {
        if isCancelling {
            return "Release to Cancel"
        }
        if isBusy {
            return "Applying…"
        }
        if isRecording {
            return "Listening…"
        }
        return defaultLabel
    }
}

struct LiveDictationBanner: View {
    let transcript: String
    let isFinalizing: Bool
    let isOnDevice: Bool
    let hint: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(CadenceTheme.recordingGlow)
                    .frame(width: 7, height: 7)

                Text(isFinalizing ? "Finishing…" : (isOnDevice ? "Listening on device" : "Listening"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CadenceTheme.inkSecondary)

                Spacer(minLength: 8)

                if !isFinalizing {
                    Text("← Slide to cancel")
                        .font(.caption2)
                        .foregroundStyle(CadenceTheme.inkTertiary)
                }
            }

            if transcript.isEmpty {
                Text(hint)
                    .font(.subheadline)
                    .foregroundStyle(CadenceTheme.inkTertiary)
                    .italic()
            } else {
                Text(transcript)
                    .font(.system(size: 16, weight: .regular, design: .serif))
                    .foregroundStyle(CadenceTheme.inkPrimary)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 420, alignment: .leading)
        .background(CadenceTheme.elevatedSurface.opacity(0.92), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(CadenceTheme.hairline, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 16, y: 6)
    }
}
